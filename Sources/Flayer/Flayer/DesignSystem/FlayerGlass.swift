import SwiftUI

/// Glass levels used across Flayer. `chrome` is the default floating material;
/// `clear` is lighter for large panels over video; `prominent` carries the accent;
/// `live` carries the live colour.
enum FlayerGlassLevel {
    case chrome
    case clear
    case prominent
    case live
}

/// Whether the macOS 26 glass branches may be used. They still sit behind `#available`; this switch can only turn them
/// off, so that the materials used on macOS 15 can be looked at on a newer system: `--render-ui --legacy-materials`
/// for pictures, and the environment variable `FLAYER_LEGACY_MATERIALS=1` for an on-screen run (the materials are then
/// the running system's, so it approximates macOS 15 and does not reproduce it).
enum FlayerGlassSupport {
    static func liquidGlass(_ snapshot: FlayerSnapshotContext? = nil) -> Bool {
        if snapshot?.legacyMaterials == true { return false }
        return ProcessInfo.processInfo.environment["FLAYER_LEGACY_MATERIALS"] != "1"
    }
}

/// Floating chrome material. Over video (the on-video family) it is Liquid Glass on macOS 26+, a material on
/// older systems and an opaque panel under Reduce Transparency, each over a dark underlay that keeps small text
/// legible on bright frames. Off video (the surface family: panels on the home screen) it is a system material
/// that follows light and dark, or the opaque panel colour under Reduce Transparency. In the room (the main window while
/// nothing plays) there are no panels: `chrome` and `clear` draw nothing, and what really floats there uses `roomGlass`.
struct FlayerGlassModifier<S: InsettableShape>: ViewModifier {
    var level: FlayerGlassLevel
    var shape: S
    var interactive: Bool
    /// A panel that is read (not a control on the video): its underlay over video is `panelFill`.
    var reading = false
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.flayerFamily) private var family

    @ViewBuilder
    func body(content: Content) -> some View {
        if family == .room, level == .chrome || level == .clear {
            content
        } else if family == .room, level == .prominent {
            content.roomGlass(in: shape, tint: RoomGlassTint.toast, interactive: interactive)
        } else if level == .prominent || level == .live {
            tinted(content)
        } else if family == .surface {
            surface(content)
        } else {
            onVideo(content)
        }
    }

    // MARK: On video

    private var underlay: Color { reading ? FlayerPalette.OnVideo.panelFill : FlayerPalette.OnVideo.hudFill }

    @ViewBuilder
    private func onVideo(_ content: Content) -> some View {
        if reduceTransparency {
            content
                .background(shape.fill(FlayerPalette.OnVideo.solidPanel))
                .overlay(shape.flayerOutline(FlayerPalette.OnVideo.hairlineStrong, lineWidth: 1))
        } else if snapshot?.standInGlass == true, snapshot?.legacyMaterials != true {
            // Offscreen snapshots cannot capture glass or blur: a flat tint of the same tone stands in for it.
            let tone = FlayerSnapshotContext.standIn(level, family: .onVideo, reading: reading)
            content
                .background(shape.fill(tone.base))
                .overlay(shape.fill(tone.lift))
                .overlay(shape.flayerOutline(increaseContrast ? FlayerPalette.OnVideo.hairlineStrong : FlayerPalette.OnVideo.hairline, lineWidth: 1))
        } else if FlayerGlassSupport.liquidGlass(snapshot), #available(macOS 26.0, *) {
            content
                .background(shape.fill(underlay))
                .glassEffect(level == .clear ? Glass.clear.interactiveIf(interactive) : Glass.regular.interactiveIf(interactive), in: shape)
                .overlay(increaseContrast ? shape.flayerOutline(FlayerPalette.OnVideo.hairlineStrong, lineWidth: 1) : nil)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(shape.fill(underlay))
                .overlay(shape.flayerOutline(increaseContrast ? FlayerPalette.OnVideo.hairlineStrong : FlayerPalette.OnVideo.hairline,
                                             lineWidth: increaseContrast ? 1 : 0.5))
        }
    }

    // MARK: Surface

    /// The one place that decides what a floating panel is made of over the home surface (nothing playing): an opaque surface
    /// panel, the window background, fully opaque, over the material, with a hairline, so nothing of the poster wall shows through
    /// rows or chips. Over video the panel is glass instead (`onVideo`). Overlays dim what is behind them through
    /// `FlayerOverlayDim`.
    @ViewBuilder
    private func surface(_ content: Content) -> some View {
        if reduceTransparency {
            content
                .background(shape.fill(FlayerPalette.Surface.background))
                .overlay(shape.flayerOutline(FlayerPalette.hairlineStrong, lineWidth: 1))
        } else if snapshot?.standInGlass == true {
            let tone = FlayerSnapshotContext.standIn(level, family: .surface)
            content
                .background(shape.fill(tone.base))
                .overlay(shape.fill(tone.lift))
                .overlay(shape.flayerOutline(FlayerPalette.hairline, lineWidth: FlayerMetrics.hairlineWidth))
        } else {
            content
                .background(.regularMaterial, in: shape)
                .background(shape.fill(FlayerPalette.Surface.background.opacity(FlayerMetrics.panelSurfaceOpacity)))
                .overlay(shape.flayerOutline(increaseContrast ? FlayerPalette.hairlineStrong : FlayerPalette.hairline,
                                             lineWidth: increaseContrast ? 1 : FlayerMetrics.hairlineWidth))
        }
    }

    // MARK: Prominent and live (same in both families)

    @ViewBuilder
    private func tinted(_ content: Content) -> some View {
        let tint = level == .live ? FlayerPalette.live : FlayerPalette.accent
        if reduceTransparency {
            content
                .background(shape.fill(tint))
                .overlay(shape.flayerOutline(FlayerPalette.hairlineStrong, lineWidth: 1))
        } else if snapshot?.standInGlass == true, snapshot?.legacyMaterials != true {
            let tone = FlayerSnapshotContext.standIn(level, family: family)
            content
                .background(shape.fill(tone.base))
                .overlay(increaseContrast ? shape.flayerOutline(FlayerPalette.hairlineStrong, lineWidth: 1) : nil)
        } else if FlayerGlassSupport.liquidGlass(snapshot), #available(macOS 26.0, *) {
            content
                .glassEffect(Glass.regular.tint(tint.opacity(0.75)).interactiveIf(interactive), in: shape)
                .overlay(increaseContrast ? shape.flayerOutline(FlayerPalette.hairlineStrong, lineWidth: 1) : nil)
        } else {
            content
                .background(shape.fill(tint.opacity(0.92)))
                .overlay(shape.flayerOutline(FlayerPalette.hairline, lineWidth: 0.5))
        }
    }
}

@available(macOS 26.0, *)
private extension Glass {
    func interactiveIf(_ interactive: Bool) -> Glass { interactive ? self.interactive() : self }
}

private extension InsettableShape {
    /// Drawn inside the shape's edge, so the hairline never sticks out past a curved end.
    func flayerOutline<Style: ShapeStyle>(_ style: Style, lineWidth: CGFloat) -> some View {
        strokeBorder(style, lineWidth: lineWidth).clipShape(self)
    }
}

extension View {
    func flayerGlass<S: InsettableShape>(_ level: FlayerGlassLevel = .chrome, in shape: S, interactive: Bool = false) -> some View {
        modifier(FlayerGlassModifier(level: level, shape: shape, interactive: interactive))
    }

    /// `reading`: a panel whose text is read over the video, so its underlay is the stronger `panelFill`.
    func flayerGlass(_ level: FlayerGlassLevel = .chrome, cornerRadius: CGFloat, interactive: Bool = false, reading: Bool = false) -> some View {
        modifier(FlayerGlassModifier(level: level,
                                     shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                                     interactive: interactive, reading: reading))
    }

    /// Groups sibling glass shapes so they blend and morph together on macOS 26+.
    @ViewBuilder
    func flayerGlassGroup(spacing: CGFloat = FlayerSpace.md) -> some View {
        if FlayerGlassSupport.liquidGlass(), #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
    }
}
