import SwiftUI
import AppKit

// Flayer design tokens.
//
// Three colour families, chosen by the view hierarchy rather than by each view:
//  - `.room`: the main window while nothing plays. Dark in both appearances: white text on the current film
//    (`RoomTokens.swift`).
//  - `.onVideo`: everything drawn in the player window while media is loaded. Dark-locked and fixed,
//    independent of the system appearance (white text over video, white-alpha fills, black scrims).
//  - `.surface`: the home screen, dialog panels, the settings window, utility windows and the live
//    browser. System semantic colours, so light/dark and Increase Contrast come from the system.
// The player root publishes the family through `EnvironmentValues.flayerFamily` (see `flayerFamilyRoot`);
// the adaptive tokens at the top level of `FlayerPalette` (`textPrimary`, `hairline`, `fillHover`, ...)
// resolve against it, so a view writes `.foregroundStyle(FlayerPalette.textSecondary)` and is right in both.
// `FlayerPalette.Surface` / `FlayerPalette.OnVideo` give a fixed family explicitly (backdrops, tests).
// Under Command Line Tools SwiftUI's @State macro is unavailable: views keep local
// state in `FlayerLocal` boxes held by @StateObject instead.

/// Which colour family a view hierarchy is drawn in.
enum FlayerFamily: Equatable, Sendable {
    /// Follows the system appearance and accessibility settings.
    case surface
    /// Dark-locked chrome over video.
    case onVideo
    /// The main window while nothing plays: dark-locked, white text on a ground made from the current film.
    case room
}

private struct FlayerFamilyKey: EnvironmentKey {
    static let defaultValue = FlayerFamily.surface
}

extension EnvironmentValues {
    /// The colour family the adaptive `FlayerPalette` tokens resolve against. Surface unless an ancestor says otherwise.
    var flayerFamily: FlayerFamily {
        get { self[FlayerFamilyKey.self] }
        set { self[FlayerFamilyKey.self] = newValue }
    }
}

/// Sets the family for a subtree. On video the colour scheme is locked to dark; otherwise the scheme the
/// parent had (the system's) is kept.
private struct FlayerFamilyRoot: ViewModifier {
    let family: FlayerFamily
    @Environment(\.colorScheme) private var inherited

    func body(content: Content) -> some View {
        content
            .environment(\.flayerFamily, family)
            .environment(\.colorScheme, family == .surface ? inherited : .dark)
    }
}

extension View {
    /// Draws this subtree in a colour family: `.onVideo` and `.room` lock it dark, `.surface` follows the system.
    func flayerFamilyRoot(_ family: FlayerFamily) -> some View {
        modifier(FlayerFamilyRoot(family: family))
    }
}

/// A token whose value depends on the colour family and on Increase Contrast. It is a `ShapeStyle`, so it
/// goes wherever a colour style does (`foregroundStyle`, `fill`, `stroke`, `background`).
struct FlayerToken: ShapeStyle {
    enum Role: CaseIterable, Sendable {
        case text, textSecondary, textTertiary, textDisabled
        case hairline, hairlineStrong
        case fillSubtle, fillHover, fillPressed
        /// Slider and scrubber: the unfilled track, the buffered part and the played part.
        case track, trackBuffered, played
        /// Highlight behind a selected row or segment.
        case selection
        /// Keyboard focus ring.
        case focusRing
        /// Fill of a prominent button, and the text on it.
        case prominentFill, onProminent
        /// A control sitting on the page: a text field's fill, a selected segment.
        case field, raised
        /// Primary label colour at 5 %: the resting fill of cards, notices and the search field.
        case quietFill
        /// Primary label colour at 8 %: a selected sidebar row, a hovered card, an icon tile.
        case selectedFill
        /// Primary label colour at 12 %: a secondary button under the pointer.
        case controlHover
    }

    let role: Role

    func resolve(in environment: EnvironmentValues) -> Color {
        FlayerPalette.color(role, family: environment.flayerFamily, increasedContrast: environment.flayerIncreaseContrast)
    }
}

/// The accent of a glyph or a dot that says "on", "chosen" or "yours". In the room the accent is not used (the film's own colours are
/// there), so the mark is the text colour.
struct FlayerMarkStyle: ShapeStyle {
    static func color(family: FlayerFamily) -> Color { family == .room ? RoomPalette.color(.text, increasedContrast: false) : FlayerPalette.accent }
    func resolve(in environment: EnvironmentValues) -> Color { Self.color(family: environment.flayerFamily) }
}

enum FlayerPalette {
    static let mark = FlayerMarkStyle()

    // MARK: Surface family: system semantic colours

    /// Home screen, dialogs, settings and utility windows. Every value is a dynamic system colour, so light/dark
    /// and Increase Contrast need no code here.
    enum Surface {
        static let nsBackground = NSColor.windowBackgroundColor
        static let nsPanel = NSColor.controlBackgroundColor
        static let nsText = NSColor.labelColor
        /// The system secondary and tertiary labels are too faint on the window background (3.9:1 and 1.9:1 in
        /// light, 2.3:1 for tertiary in dark), so these two keep the label colour but at alphas that reach 4.5:1
        /// (the contrast test pins them). Tertiary text carries information (counts, paths, hints), so it meets
        /// the same ratio as secondary, on the window background and on the strongest colour wash.
        static let nsTextSecondary = dynamicLabel(lightAlpha: 0.62, darkAlpha: 0.68)
        static let nsTextTertiary = dynamicLabel(lightAlpha: 0.56, darkAlpha: 0.52)
        static let nsTextDisabled = NSColor.quaternaryLabelColor
        static let nsHairline = NSColor.separatorColor
        static let nsAccent = NSColor.controlAccentColor
        /// Primary label colour at a fixed alpha: the fills of hovered, pressed and quiet controls.
        /// Built from an explicit black / white pair rather than `labelColor.withAlphaComponent`: a derived system
        /// colour is resolved once against the application appearance, so it stayed dark inside a dark-appearance
        /// hosting view that the application itself is not in (offscreen snapshots, a dark-locked window).
        static func nsLabel(alpha: CGFloat) -> NSColor { dynamicLabel(lightAlpha: alpha, darkAlpha: alpha) }
        /// Black (light) or white (dark) at a given alpha.
        static func dynamicLabel(lightAlpha: CGFloat, darkAlpha: CGFloat) -> NSColor {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    ? NSColor.white.withAlphaComponent(darkAlpha) : NSColor.black.withAlphaComponent(lightAlpha)
            }
        }

        /// The selected segment and other raised pieces on a quiet track: the panel white in light, but a
        /// lighter fill than the track in dark (the dark panel colour is darker than the track it sits on).
        static let nsRaised = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.18) : NSColor.white
        }

        static let background = Color(nsColor: nsBackground)
        static let panel = Color(nsColor: nsPanel)
        static let raised = Color(nsColor: nsRaised)
        static let text = Color(nsColor: nsText)
        static let textSecondary = Color(nsColor: nsTextSecondary)
        static let textTertiary = Color(nsColor: nsTextTertiary)
        static let textDisabled = Color(nsColor: nsTextDisabled)
        static let hairline = Color(nsColor: nsHairline)
        static let hairlineStrong = Color(nsColor: nsLabel(alpha: 0.2))
        /// The ring of a brand dot whose colour is close to its ground: white 24 % in dark, black 12 % in light.
        static let brandDotRing = Color(nsColor: dynamicLabel(lightAlpha: 0.12, darkAlpha: 0.24))
        /// The dark letter on a platform's brand dot: pure black, the only one that reaches 4.5:1 on every dot that takes it.
        static let brandDotInk = Color.black
        static let fillSubtle = Color(nsColor: nsLabel(alpha: 0.05))
        static let fillHover = Color(nsColor: nsLabel(alpha: 0.09))
        static let fillPressed = Color(nsColor: nsLabel(alpha: 0.14))
        /// The design language's two quiet fills: the primary label at 5 % and at 8 %.
        static let quietFill = Color(nsColor: nsLabel(alpha: 0.05))
        static let selectedFill = Color(nsColor: nsLabel(alpha: 0.08))
        /// A secondary button under the pointer.
        static let controlHover = Color(nsColor: nsLabel(alpha: 0.12))
        static let track = Color(nsColor: nsLabel(alpha: 0.16))
        static let trackBuffered = Color(nsColor: nsLabel(alpha: 0.28))
        /// The system accent colour: selection, focus ring, sliders and prominent buttons on surfaces.
        static let accent = Color(nsColor: nsAccent)

        /// Under Increase Contrast the quiet tokens step up: the system label colours do not do it for the
        /// translucent alphas used above, so the environment flag selects these.
        enum Increased {
            static let textSecondary = Color(nsColor: dynamicLabel(lightAlpha: 0.80, darkAlpha: 0.84))
            static let textTertiary = Color(nsColor: dynamicLabel(lightAlpha: 0.64, darkAlpha: 0.68))
            static let hairline = Color(nsColor: nsLabel(alpha: 0.35))
            static let hairlineStrong = Color(nsColor: nsLabel(alpha: 0.50))
            static let fillSubtle = Color(nsColor: nsLabel(alpha: 0.08))
            static let fillHover = Color(nsColor: nsLabel(alpha: 0.14))
            static let fillPressed = Color(nsColor: nsLabel(alpha: 0.20))
            static let quietFill = Color(nsColor: nsLabel(alpha: 0.08))
            static let selectedFill = Color(nsColor: nsLabel(alpha: 0.14))
            static let controlHover = Color(nsColor: nsLabel(alpha: 0.18))
            static let track = Color(nsColor: nsLabel(alpha: 0.30))
            static let trackBuffered = Color(nsColor: nsLabel(alpha: 0.45))
        }
    }

    // MARK: On-video family: fixed, dark-locked

    /// Chrome drawn over video. Fixed values: white text, white-alpha fills, black scrims.
    enum OnVideo {
        static let canvas = Color.black
        /// Opaque panel for Reduce Transparency and for glass-less fallbacks.
        static let solidPanel = Color(hex: 0x15171C)
        static let solidPanelRaised = Color(hex: 0x1D2027)

        static let text = Color.white
        static func textSecondary(increasedContrast: Bool = false) -> Color { Color.white.opacity(FlayerPalette.textOpacity(.secondary, increasedContrast: increasedContrast)) }
        static func textTertiary(increasedContrast: Bool = false) -> Color { Color.white.opacity(FlayerPalette.textOpacity(.tertiary, increasedContrast: increasedContrast)) }
        static func textDisabled(increasedContrast: Bool = false) -> Color { Color.white.opacity(FlayerPalette.textOpacity(.disabled, increasedContrast: increasedContrast)) }

        static let hairline = Color.white.opacity(0.16)
        static let hairlineStrong = Color.white.opacity(0.28)
        static let fillSubtle = Color.white.opacity(0.08)
        static let fillHover = Color.white.opacity(0.14)
        static let fillPressed = Color.white.opacity(0.20)
        /// The design language's selection and field fills over video: white at 12 % and at 10 %, and a secondary button under the pointer.
        static let selectedFill = Color.white.opacity(0.12)
        static let controlHover = Color.white.opacity(0.18)
        static let field = Color.white.opacity(0.10)
        static let track = Color.white.opacity(0.28)
        static let trackBuffered = Color.white.opacity(0.45)
        static let played = Color.white
        /// Track of a progress bar drawn on a poster image (any picture, so it is fixed).
        static let posterProgressTrack = Color.black.opacity(0.55)
        static let posterProgressGradientOpacity = 0.60

        /// Opacity of the black underlay behind HUD glass. It has to carry white secondary text over a pure
        /// white frame (the contrast test composites the text over exactly this fill), so it is stronger than
        /// the material alone would make it.
        static let hudUnderlayOpacity = 0.70
        static let hudFill = Color.black.opacity(hudUnderlayOpacity)
        /// The underlay of a reading panel over video (drive browser, quick search, palette, in-window sheets, inspector). Text there
        /// is read, not glanced at: secondary text on a selected row over a pure white picture needs 4.5:1, which the 0.70 of the
        /// HUD does not reach (the contrast test pins it). The transport bar and the top-bar pills keep `hudUnderlayOpacity`.
        static let panelUnderlayOpacity = 0.82
        static let panelFill = Color.black.opacity(panelUnderlayOpacity)

        /// Gradient scrims that keep chrome legible over bright video.
        /// The capsule and the title pill carry their own glass, so the scrims only lift the area around them: at most
        /// 0.4 opacity, eased in three stops so the edge of the gradient does not show.
        static let scrimMaxOpacity = 0.4
        static let topScrim = LinearGradient(stops: [.init(color: Color.black.opacity(scrimMaxOpacity), location: 0),
                                                     .init(color: Color.black.opacity(scrimMaxOpacity * 0.4), location: 0.5),
                                                     .init(color: Color.black.opacity(0), location: 1)], startPoint: .top, endPoint: .bottom)
        static let bottomScrim = LinearGradient(stops: [.init(color: Color.black.opacity(0), location: 0),
                                                        .init(color: Color.black.opacity(scrimMaxOpacity * 0.4), location: 0.5),
                                                        .init(color: Color.black.opacity(scrimMaxOpacity), location: 1)], startPoint: .top, endPoint: .bottom)
    }

    // MARK: Adaptive tokens (family from the environment)

    static let textPrimary = FlayerToken(role: .text)
    static let textSecondary = FlayerToken(role: .textSecondary)
    static let textTertiary = FlayerToken(role: .textTertiary)
    static let textDisabled = FlayerToken(role: .textDisabled)
    static let hairline = FlayerToken(role: .hairline)
    static let hairlineStrong = FlayerToken(role: .hairlineStrong)
    static let fillSubtle = FlayerToken(role: .fillSubtle)
    static let fillHover = FlayerToken(role: .fillHover)
    static let fillPressed = FlayerToken(role: .fillPressed)
    static let quietFill = FlayerToken(role: .quietFill)
    static let selectedFill = FlayerToken(role: .selectedFill)
    static let controlHover = FlayerToken(role: .controlHover)
    static let trackBackground = FlayerToken(role: .track)
    static let trackBuffered = FlayerToken(role: .trackBuffered)
    /// Played part of a slider: white on video, the accent on surfaces.
    static let played = FlayerToken(role: .played)
    static let selection = FlayerToken(role: .selection)
    static let focusRing = FlayerToken(role: .focusRing)
    static let field = FlayerToken(role: .field)
    static let raised = FlayerToken(role: .raised)
    static let prominentFill = FlayerToken(role: .prominentFill)
    static let onProminent = FlayerToken(role: .onProminent)

    /// The system accent colour, for controls that take a `Color` tint (switches, sliders, `tint(_:)`).
    static let accent = Surface.accent
    /// Top and bottom scrims exist only over video.
    static let topScrim = OnVideo.topScrim
    static let bottomScrim = OnVideo.bottomScrim

    /// Resolves an adaptive role for a family. The SwiftUI path goes through `FlayerToken`; tests call this directly.
    static func color(_ role: FlayerToken.Role, family: FlayerFamily, increasedContrast: Bool) -> Color {
        switch family {
        case .surface where increasedContrast:
            switch role {
            case .textSecondary: return Surface.Increased.textSecondary
            case .textTertiary: return Surface.Increased.textTertiary
            case .hairline: return Surface.Increased.hairline
            case .hairlineStrong: return Surface.Increased.hairlineStrong
            case .fillSubtle: return Surface.Increased.fillSubtle
            case .fillHover: return Surface.Increased.fillHover
            case .fillPressed: return Surface.Increased.fillPressed
            case .track: return Surface.Increased.track
            case .trackBuffered: return Surface.Increased.trackBuffered
            case .selection: return Surface.accent.opacity(0.28)
            case .quietFill: return Surface.Increased.quietFill
            case .selectedFill: return Surface.Increased.selectedFill
            case .controlHover: return Surface.Increased.controlHover
            case .field: return Surface.Increased.quietFill
            default: return color(role, family: .surface, increasedContrast: false)
            }
        case .surface:
            switch role {
            case .text: return Surface.text
            case .textSecondary: return Surface.textSecondary
            case .textTertiary: return Surface.textTertiary
            case .textDisabled: return Surface.textDisabled
            case .hairline: return Surface.hairline
            case .hairlineStrong: return Surface.hairlineStrong
            case .fillSubtle: return Surface.fillSubtle
            case .fillHover: return Surface.fillHover
            case .fillPressed: return Surface.fillPressed
            case .track: return Surface.track
            case .trackBuffered: return Surface.trackBuffered
            case .played, .focusRing, .prominentFill: return Surface.accent
            case .selection: return Surface.accent.opacity(0.18)
            case .onProminent: return .white
            case .field: return Surface.quietFill
            case .raised: return Surface.raised
            case .quietFill: return Surface.quietFill
            case .selectedFill: return Surface.selectedFill
            case .controlHover: return Surface.controlHover
            }
        case .room: return RoomPalette.color(role, increasedContrast: increasedContrast)
        case .onVideo:
            switch role {
            case .text: return OnVideo.text
            case .textSecondary: return OnVideo.textSecondary(increasedContrast: increasedContrast)
            case .textTertiary: return OnVideo.textTertiary(increasedContrast: increasedContrast)
            case .textDisabled: return OnVideo.textDisabled(increasedContrast: increasedContrast)
            case .hairline: return OnVideo.hairline
            case .hairlineStrong: return OnVideo.hairlineStrong
            case .fillSubtle: return OnVideo.fillSubtle
            case .fillHover: return OnVideo.fillHover
            case .fillPressed: return OnVideo.fillPressed
            case .track: return OnVideo.track
            case .trackBuffered: return OnVideo.trackBuffered
            case .played: return OnVideo.played
            case .selection: return OnVideo.fillPressed
            case .focusRing: return Color.white.opacity(0.92)
            case .prominentFill: return Color.white
            case .onProminent: return Color.black.opacity(0.88)
            case .field: return OnVideo.field
            case .raised: return OnVideo.fillPressed
            case .quietFill: return OnVideo.fillSubtle
            case .selectedFill: return OnVideo.selectedFill
            case .controlHover: return OnVideo.controlHover
            }
        }
    }

    // MARK: Brand (not for interface chrome)

    /// Brand flame: coral into amber. Used only for the app icon, the launch mark and the wordmark;
    /// interface chrome uses the accent.
    static let flame = Color(hex: 0xFF5B3A)
    static let ember = Color(hex: 0xFFAA3C)
    static let flameGradient = LinearGradient(colors: [flame, ember], startPoint: .leading, endPoint: .trailing)

    // MARK: Status colours (dynamic: darker on light surfaces, brighter over video)

    /// Live streams, recording and errors.
    static let live = Color.dynamic(light: 0xD91F43, dark: 0xFF3B5C)
    static let success = Color.dynamic(light: 0x1E8E5A, dark: 0x3DDC97)
    /// Text-grade success colour: meets 4.5:1 on tinted badge fills (including selected rows and Increase Contrast); fills and glyphs keep `success`.
    static let successText = Color.dynamic(light: 0x0A5332, dark: 0x5CEAA8)
    static let warning = Color.dynamic(light: 0xA85F00, dark: 0xFFC145)
    /// Text-grade warning colour: meets 4.5:1 on quiet fills and tinted badge fills (including selected rows and Increase Contrast); glyphs may keep `warning`.
    static let warningText = Color.dynamic(light: 0x6E3B00, dark: 0xFFD470)
    static let info = Color.dynamic(light: 0x0B6EB5, dark: 0x5AC8FA)

    /// Picks between two styles that may be of different types (a `Color` and an adaptive token).
    static func style<Yes: ShapeStyle, No: ShapeStyle>(_ condition: Bool, _ yes: Yes, else no: No) -> AnyShapeStyle {
        condition ? AnyShapeStyle(yes) : AnyShapeStyle(no)
    }

    enum TextLevel { case secondary, tertiary, disabled }

    /// Dimmed text levels over video. With 辅助功能 › 显示 › 增强对比度 on they stay distinguishable but read
    /// clearly. Views get the contrast from the SwiftUI environment through `FlayerToken`; the default
    /// argument reads the system setting for code outside a view.
    static func textOpacity(_ level: TextLevel, increasedContrast: Bool = FlayerAccessibility.increaseContrast) -> Double {
        switch level {
        case .secondary: return increasedContrast ? 0.86 : 0.72
        case .tertiary: return increasedContrast ? 0.72 : 0.50
        case .disabled: return increasedContrast ? 0.50 : 0.30
        }
    }
}

/// The one layer through which Flayer reads Reduce Motion, Reduce Transparency and Increase Contrast.
///
/// SwiftUI's own environment values for them cannot be set from outside, so the offscreen snapshot command could not render
/// the variants. Every Flayer view therefore reads `\.flayerReduceMotion`, `\.flayerReduceTransparency` and
/// `\.flayerIncreaseContrast` (never the system values directly; a source test checks it), and code outside a view reads
/// `FlayerAccessibility.reduceMotion` and the like. Both fall back to the system setting when nothing is overridden.
struct FlayerAccessibilityOverride: Equatable {
    var reduceMotion: Bool?
    var reduceTransparency: Bool?
    var increaseContrast: Bool?

    static let none = FlayerAccessibilityOverride()
}

enum FlayerAccessibility {
    /// What the offscreen snapshot command (`--render-ui`) forces for the whole process; nothing else sets it. It is also the default
    /// of the environment value, so views hosted anywhere in the process see it.
    nonisolated(unsafe) static var overrides: FlayerAccessibilityOverride = .none

    static var increaseContrast: Bool {
        overrides.increaseContrast ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
    static var reduceMotion: Bool {
        overrides.reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    static var reduceTransparency: Bool {
        overrides.reduceTransparency ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
}

private struct FlayerAccessibilityKey: EnvironmentKey {
    static var defaultValue: FlayerAccessibilityOverride { FlayerAccessibility.overrides }
}

extension EnvironmentValues {
    /// The override layer: nil fields fall back to the system values below.
    var flayerAccessibility: FlayerAccessibilityOverride {
        get { self[FlayerAccessibilityKey.self] }
        set { self[FlayerAccessibilityKey.self] = newValue }
    }

    /// Reduce Motion: the override, else the system setting.
    var flayerReduceMotion: Bool { flayerAccessibility.reduceMotion ?? accessibilityReduceMotion }
    /// Reduce Transparency: the override, else the system setting.
    var flayerReduceTransparency: Bool { flayerAccessibility.reduceTransparency ?? accessibilityReduceTransparency }
    /// Increase Contrast: the override, else the system setting.
    var flayerIncreaseContrast: Bool { flayerAccessibility.increaseContrast ?? (colorSchemeContrast == .increased) }
}

enum FlayerSpace {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    /// Between an icon and its label.
    static let gap: CGFloat = 6
    static let sm: CGFloat = 8
    /// Text-to-edge padding inside a control.
    static let control: CGFloat = 10
    static let md: CGFloat = 12
    /// Horizontal padding of a pill button.
    static let pill: CGFloat = 14
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    /// Distance between floating chrome and the window edge.
    static let chromeInset: CGFloat = 16
}

enum FlayerRadius {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 6
    /// Fields, rows and inner segments.
    static let control: CGFloat = 8
    static let sm: CGFloat = 10
    static let md: CGFloat = 14
    static let lg: CGFloat = 20
    static let xl: CGFloat = 26
    /// A search field.
    static let search: CGFloat = 9
    /// Floating panels: the palette, quick search, sheets, the drive browser (the same value as the hero banner).
    static let panel: CGFloat = 18
    /// The thumb of a segmented control: the track's radius less its inset.
    static let segmentThumb: CGFloat = control - FlayerSpace.xxs
    /// Floating transport panel; concentric with the window corner radius minus the chrome inset.
    static let transport: CGFloat = 24
}

/// A drop shadow: lifts floating chrome off video or off a surface.
struct FlayerShadow: Equatable, Sendable {
    var opacity: Double
    var radius: CGFloat
    var y: CGFloat

    /// A floating HUD capsule over video (transport, volume, toasts).
    static let hud = FlayerShadow(opacity: 0.45, radius: 24, y: 10)
    /// A large panel over the picture or the home screen (overlays, drive browser).
    static let panel = FlayerShadow(opacity: 0.35, radius: 30, y: 12)
    /// A search or command popover.
    static let popover = FlayerShadow(opacity: 0.40, radius: 30, y: 14)
    /// A small shadow under a thumb or a glyph.
    static let thumb = FlayerShadow(opacity: 0.35, radius: 2, y: 1)
    /// A tight shadow that keeps text readable over a bright frame.
    static let textOnVideo = FlayerShadow(opacity: 0.80, radius: 2, y: 0)
}

/// A shadow that only floats chrome over video; on a light or dark surface the hairline outline alone separates it.
private struct FlayerVideoShadow: ViewModifier {
    let shadow: FlayerShadow
    @Environment(\.flayerFamily) private var family

    func body(content: Content) -> some View {
        content.flayerShadow(family == .onVideo ? shadow : FlayerShadow(opacity: 0, radius: 0, y: 0))
    }
}

extension View {
    func flayerShadowOverVideo(_ shadow: FlayerShadow) -> some View {
        modifier(FlayerVideoShadow(shadow: shadow))
    }

    func flayerShadow(_ shadow: FlayerShadow) -> some View {
        self.shadow(color: Color.black.opacity(shadow.opacity), radius: shadow.radius, y: shadow.y)
    }
}

/// The type ramp at the standard 界面文字大小. Views use `.flayerFont(_:)` so their text follows
/// the in-app text size; these fonts remain for code that needs a plain `Font`.
enum FlayerType {
    static let display = FlayerTextStyle.display.font(scale: 1)
    static let title = FlayerTextStyle.title.font(scale: 1)
    static let headline = FlayerTextStyle.headline.font(scale: 1)
    static let body = FlayerTextStyle.body.font(scale: 1)
    static let callout = FlayerTextStyle.callout.font(scale: 1)
    static let caption = FlayerTextStyle.caption.font(scale: 1)
    static let micro = FlayerTextStyle.micro.font(scale: 1)
    static let time = FlayerTextStyle.time.font(scale: 1)
    static let timeLarge = FlayerTextStyle.timeLarge.font(scale: 1)
    static let mono = FlayerTextStyle.mono.font(scale: 1)
}

/// 设置 › 外观 › 界面文字大小. Scales Flayer's own interface text (chrome, inspector, overlays,
/// dialogs, utility panels, live browser); subtitles and danmaku keep their own size settings and
/// the settings window keeps the system size.
enum FlayerTextSize: String, Codable, CaseIterable, Identifiable {
    case small, standard, large, larger, largest

    var id: String { rawValue }

    var scale: CGFloat {
        switch self {
        case .small: return 0.9
        case .standard: return 1
        case .large: return 1.15
        case .larger: return 1.3
        case .largest: return 1.5
        }
    }

    var title: String {
        switch self {
        case .small: return FL("较小")
        case .standard: return FL("标准")
        case .large: return FL("大")
        case .larger: return FL("更大")
        case .largest: return FL("特大")
        }
    }

    /// One step up or down, stopping at the ends (显示 › 放大/缩小界面文字).
    func stepped(_ delta: Int) -> FlayerTextSize {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 1
        return all[min(max(index + delta, 0), all.count - 1)]
    }

    /// macOS gives third-party apps no system text size today; if it ever reports a larger
    /// dynamic type size, Flayer's explicit point sizes follow it as well.
    static func dynamicTypeFactor(_ size: DynamicTypeSize) -> CGFloat {
        if size >= .xxLarge { return 1.2 }
        if size == .xLarge { return 1.1 }
        return 1
    }

    static func effectiveScale(_ size: FlayerTextSize, dynamicType: DynamicTypeSize = .large) -> CGFloat {
        FlayerTextStyle.clamp(size.scale * dynamicTypeFactor(dynamicType))
    }
}

/// Font recipe that scales with 界面文字大小. At the standard size it builds exactly the font the
/// view used before, so the default look does not change by a pixel.
struct FlayerFontSpec: Equatable {
    var size: CGFloat
    var weight: Font.Weight? = nil
    var design: Font.Design? = nil
    var monospacedDigits = false
    /// System text style used verbatim at the standard size (`size` is its point size).
    var textStyle: Font.TextStyle? = nil
    /// Letter spacing in em (0.08 is 8 % of the point size); 0 leaves the font's own spacing.
    var tracking: CGFloat = 0
    /// Points added after the rounding, too few to be seen, which make it another font to the system (`FlayerFieldRemake`).
    var nudge: CGFloat = 0

    func font(scale: CGFloat) -> Font {
        let font: Font
        if let textStyle, FlayerTextStyle.clamp(scale) == 1 {
            font = Self.systemFont(textStyle)
        } else {
            font = .system(size: FlayerTextStyle.scaledSize(size, scale: scale) + nudge, weight: weight, design: design)
        }
        return monospacedDigits ? font.monospacedDigit() : font
    }

    private static func systemFont(_ style: Font.TextStyle) -> Font {
        switch style {
        case .largeTitle: return .largeTitle
        case .title: return .title
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption
        case .caption2: return .caption2
        default: return .body
        }
    }
}

enum FlayerTextStyle: CaseIterable {
    // The interface ramp: chrome, inspector, overlays, dialogs and everything on video.
    case display, title, headline, body, callout, caption, micro, time, timeLarge, mono
    // The surface styles of the design language (home screen, cards, sidebar rows, section heads). Added next to the ramp,
    // which is unchanged; each one scales with 界面文字大小 like the rest.
    case heroTitle, emptyTitle, sectionTitle, rowLabel, cardTitle, cardCaption, eyebrow, surfaceBody, groupLabel
    // The room: the main window while nothing plays, and the text over a film. The film's title takes its size from `RoomLayout`.
    case roomTitle, roomTitleLarge, roomPage, roomDialogTitle, roomWord, roomFolder, roomShelf, roomCategory, roomLine, roomButton,
         roomMeta, roomBody, roomCaption, roomNote

    /// The styles of the original ramp (their sizes and weights are pinned by a test and do not move).
    static let ramp: [FlayerTextStyle] = [.display, .title, .headline, .body, .callout, .caption, .micro, .time, .timeLarge, .mono]
    /// The surface styles added by the design language.
    static let surface: [FlayerTextStyle] = [.heroTitle, .emptyTitle, .sectionTitle, .rowLabel, .cardTitle, .cardCaption, .eyebrow, .surfaceBody, .groupLabel]
    /// The styles of the room.
    static let room: [FlayerTextStyle] = [.roomTitle, .roomTitleLarge, .roomPage, .roomDialogTitle, .roomWord, .roomFolder, .roomShelf, .roomCategory, .roomLine,
                                          .roomButton, .roomMeta, .roomBody, .roomCaption, .roomNote]

    var baseSize: CGFloat {
        switch self {
        case .heroTitle: return 30
        case .emptyTitle: return 28
        case .display: return 34
        case .sectionTitle: return 20
        case .title, .timeLarge: return 15
        case .rowLabel, .cardTitle, .surfaceBody: return 14
        case .headline, .body: return 13
        case .callout, .time, .cardCaption, .groupLabel: return 12
        case .caption, .mono, .eyebrow: return 11
        case .micro: return 10
        case .roomTitle: return 42
        case .roomTitleLarge: return 46
        case .roomPage: return 30
        case .roomDialogTitle: return 26
        case .roomWord: return 22
        case .roomFolder: return 20
        case .roomShelf: return 19
        case .roomCategory: return 17
        case .roomLine: return 16
        case .roomButton: return 15
        case .roomMeta, .roomBody: return 14
        case .roomCaption: return 13
        case .roomNote: return 12.5
        }
    }

    var weight: Font.Weight {
        switch self {
        case .display, .heroTitle, .emptyTitle, .sectionTitle: return .bold
        case .title, .headline, .micro, .timeLarge, .cardTitle, .groupLabel: return .semibold
        case .body, .callout, .mono, .rowLabel, .cardCaption, .surfaceBody: return .regular
        case .caption, .time, .eyebrow: return .medium
        case .roomTitle, .roomTitleLarge, .roomPage, .roomDialogTitle, .roomWord, .roomShelf: return .bold
        case .roomFolder, .roomCategory, .roomLine, .roomButton: return .semibold
        case .roomMeta, .roomCaption: return .medium
        case .roomBody, .roomNote: return .regular
        }
    }

    /// The weight a style takes when it is emphasised: a selected row, a chip label. Other styles keep theirs.
    var emphasizedWeight: Font.Weight {
        switch self {
        case .rowLabel, .cardCaption: return .semibold
        default: return weight
        }
    }

    var design: Font.Design? {
        switch self {
        case .display, .time, .timeLarge: return .rounded
        case .mono: return .monospaced
        case .title, .headline, .body, .callout, .caption, .micro,
             .heroTitle, .emptyTitle, .sectionTitle, .rowLabel, .cardTitle, .cardCaption, .eyebrow, .surfaceBody, .groupLabel,
             .roomTitle, .roomTitleLarge, .roomPage, .roomDialogTitle, .roomWord, .roomFolder, .roomShelf, .roomCategory, .roomLine, .roomButton,
             .roomMeta, .roomBody, .roomCaption, .roomNote: return nil
        }
    }

    /// Letter spacing in em: the eyebrow is tracked out (0.08 em), a film's title drawn a little closer (0.4 pt at 42).
    var tracking: CGFloat {
        switch self {
        case .eyebrow: return 0.08
        case .roomTitle, .roomTitleLarge: return -0.0095
        default: return 0
        }
    }

    /// Timecodes never jitter: tabular digits.
    var monospacedDigits: Bool { self == .time || self == .timeLarge }

    var spec: FlayerFontSpec { spec(emphasized: false) }

    func spec(emphasized: Bool) -> FlayerFontSpec {
        FlayerFontSpec(size: baseSize, weight: emphasized ? emphasizedWeight : weight, design: design, monospacedDigits: monospacedDigits, tracking: tracking)
    }

    static let scaleRange: ClosedRange<CGFloat> = 0.8...1.6

    static func clamp(_ scale: CGFloat) -> CGFloat { min(max(scale, scaleRange.lowerBound), scaleRange.upperBound) }

    /// Scaled point size, rounded to half points; the standard size returns `base` untouched.
    static func scaledSize(_ base: CGFloat, scale: CGFloat) -> CGFloat {
        let factor = clamp(scale)
        return factor == 1 ? base : (base * factor * 2).rounded() / 2
    }

    func pointSize(scale: CGFloat) -> CGFloat { Self.scaledSize(baseSize, scale: scale) }

    func font(scale: CGFloat) -> Font { spec.font(scale: scale) }
}

extension Font {
    /// SF Symbol drawn inside a fixed-size frame (icon buttons, posters, badges of fixed size).
    /// Deliberately does not follow 界面文字大小, which would overflow the frame; glyphs that sit
    /// beside text use `.flayerFont(size:)` instead.
    static func flayerGlyph(_ size: CGFloat, weight: Font.Weight? = nil) -> Font {
        .system(size: size, weight: weight)
    }
}

private struct FlayerTextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// Effective interface text scale, set at every Flayer hosting root.
    var flayerTextScale: CGFloat {
        get { self[FlayerTextScaleKey.self] }
        set { self[FlayerTextScaleKey.self] = newValue }
    }
}

private struct FlayerFontModifier: ViewModifier {
    let spec: FlayerFontSpec
    @Environment(\.flayerTextScale) private var scale

    func body(content: Content) -> some View {
        if spec.tracking == 0 {
            content.font(spec.font(scale: scale))
        } else {
            content.font(spec.font(scale: scale)).tracking(FlayerTextStyle.scaledSize(spec.size, scale: scale) * spec.tracking)
        }
    }
}

extension FlayerTextStyle {
    /// What unstyled text and the standard controls take over, so that they follow too; the standard size leaves the system default alone.
    static func inherited(scale: CGFloat) -> Font? { scale == 1 ? nil : body.font(scale: scale) }
}

/// Reads 界面文字大小 (live: the store is observable) and publishes it to the hierarchy.
private struct FlayerTextScaleRoot: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        let scale = FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize, dynamicType: dynamicTypeSize)
        content
            .environment(\.flayerTextScale, scale)
            .font(FlayerTextStyle.inherited(scale: scale))
    }
}

private struct FlayerTextScaleCap: ViewModifier {
    let cap: CGFloat
    @Environment(\.flayerTextScale) private var scale

    func body(content: Content) -> some View {
        content.environment(\.flayerTextScale, min(scale, cap))
    }
}

extension View {
    /// Interface text in a Flayer type style, following 界面文字大小.
    func flayerFont(_ style: FlayerTextStyle) -> some View {
        modifier(FlayerFontModifier(spec: style.spec))
    }

    /// A surface style in its emphasised weight (a selected sidebar row, a chip label).
    func flayerFont(_ style: FlayerTextStyle, emphasized: Bool) -> some View {
        modifier(FlayerFontModifier(spec: style.spec(emphasized: emphasized)))
    }

    /// A style at the size the window's layout asks for (a film's title); nil keeps the style's own size.
    func flayerFont(_ style: FlayerTextStyle, at size: CGFloat?) -> some View {
        var spec = style.spec
        if let size { spec.size = size }
        return modifier(FlayerFontModifier(spec: spec))
    }

    /// A recipe a component worked out for itself.
    func flayerFont(_ spec: FlayerFontSpec) -> some View { modifier(FlayerFontModifier(spec: spec)) }

    /// A one-off size (a glyph beside text, a page title) that follows 界面文字大小.
    func flayerFont(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil, monospacedDigits: Bool = false) -> some View {
        modifier(FlayerFontModifier(spec: FlayerFontSpec(size: size, weight: weight, design: design, monospacedDigits: monospacedDigits)))
    }

    /// A system text style, unchanged at the standard size and scaled from `size` otherwise.
    func flayerFont(_ textStyle: Font.TextStyle, size: CGFloat) -> some View {
        modifier(FlayerFontModifier(spec: FlayerFontSpec(size: size, textStyle: textStyle)))
    }

    /// Applied once at every Flayer hosting root.
    func flayerTextScaleRoot() -> some View {
        modifier(FlayerTextScaleRoot())
    }

    /// Limits the text scale for a cramped surface such as the mini player.
    func flayerTextScaleCap(_ cap: CGFloat) -> some View {
        modifier(FlayerTextScaleCap(cap: cap))
    }
}

enum FlayerMotion {
    /// A named motion curve. It is deliberately not an `Animation`: the only way to turn one into an animation
    /// is `adaptive(_:reduceMotion:)` (SwiftUI) or `animate(_:reduceMotion:_:)` (AppKit), so Reduce Motion is
    /// honoured everywhere by construction.
    struct Curve: Sendable {
        fileprivate let animation: Animation
        /// Length in seconds, for AppKit animators.
        let seconds: TimeInterval
    }

    /// Hover, press and small state changes.
    static let quick = Curve(animation: .snappy(duration: 0.16), seconds: 0.16)
    /// Most transitions: overlays, posters, selection.
    static let standard = Curve(animation: .smooth(duration: 0.30), seconds: 0.30)
    /// Panels that dock or undock (the inspector). No bounce.
    static let emphasized = Curve(animation: .spring(duration: 0.35, bounce: 0), seconds: 0.35)
    /// Chrome showing and hiding on pointer activity.
    static let chrome = Curve(animation: .easeInOut(duration: 0.22), seconds: 0.22)

    /// A page of the room coming up out of the ground, after the old one has sunk back into it (`pageOut`).
    static let page = Curve(animation: .smooth(duration: 0.32).delay(0.18), seconds: 0.50)
    static let pageOut = Curve(animation: .easeOut(duration: 0.18), seconds: 0.18)
    /// The ground changing to another film (the stage draws it frame by frame; this is its length), and going in or out of focus.
    static let ground = Curve(animation: .smooth(duration: 0.80), seconds: 0.80)
    static let groundFocus = Curve(animation: .smooth(duration: 0.50), seconds: 0.50)
    /// The band of light gliding to another row.
    static let beam = Curve(animation: .spring(duration: 0.26, bounce: 0), seconds: 0.26)
    /// A still becoming the current one.
    static let picture = Curve(animation: .easeOut(duration: 0.35), seconds: 0.35)
    /// The words about a film: the old ones go first, the new ones follow.
    static let wordsOut = Curve(animation: .easeOut(duration: 0.34), seconds: 0.34)
    static let wordsIn = Curve(animation: .easeOut(duration: 0.40).delay(0.30), seconds: 0.70)
    /// A toast coming and going.
    static let toast = Curve(animation: .easeInOut(duration: 0.20), seconds: 0.20)
    /// How long the pointer rests on a row before the ground follows it.
    static let groundDwell: TimeInterval = 0.32

    /// Seconds of pointer inactivity before chrome and cursor hide during playback.
    static let chromeIdleDelay: TimeInterval = 2.6
    static let osdDuration: TimeInterval = 1.6
    /// Length of the crossfade that replaces every animation under Reduce Motion.
    static let reducedDuration: TimeInterval = 0.1

    /// Honors Reduce Motion: animations collapse to a short crossfade.
    static func adaptive(_ curve: Curve, reduceMotion: Bool) -> Animation {
        reduceMotion ? .linear(duration: reducedDuration) : curve.animation
    }

    /// The animation for a change that Reduce Motion removes altogether (a poster's lift or fade-in); nil then.
    static func optional(_ curve: Curve, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : curve.animation
    }

    /// Runs AppKit property changes inside an animation group that honours Reduce Motion (a short fade).
    /// Assign through `animator()` or rely on `allowsImplicitAnimation` for layer-backed properties.
    @MainActor
    static func animate(_ curve: Curve, reduceMotion: Bool = FlayerAccessibility.reduceMotion, _ changes: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? reducedDuration : curve.seconds
            context.allowsImplicitAnimation = true
            changes()
        }
    }

    /// Duration for a Core Animation the caller builds itself.
    static func duration(_ curve: Curve, reduceMotion: Bool = FlayerAccessibility.reduceMotion) -> TimeInterval {
        reduceMotion ? reducedDuration : curve.seconds
    }

    /// Insertion/removal styles. Every one fades; `move` and `scale` add motion that Reduce Motion drops.
    enum TransitionKind: Equatable {
        case fade
        /// A page of the room: comes up 10 pt out of the ground, sinks back into it where it stands.
        case page
        /// The words about a film: the old ones fade before the new ones come.
        case words
        /// Slides in over this many points and fades (the drawer).
        case slide(CGFloat)
        /// Slides in from an edge.
        case move(Edge)
        /// Grows from `scale` around `anchor`.
        case scale(CGFloat, anchor: UnitPoint = .center)
    }

    static func resolvedKind(_ kind: TransitionKind, reduceMotion: Bool) -> TransitionKind {
        reduceMotion ? .fade : kind
    }

    static func transition(_ kind: TransitionKind, reduceMotion: Bool) -> AnyTransition {
        switch resolvedKind(kind, reduceMotion: reduceMotion) {
        case .fade: return .opacity
        case .page:
            return .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)).animation(page.animation), removal: .opacity.animation(pageOut.animation))
        case .words: return .asymmetric(insertion: .opacity.animation(wordsIn.animation), removal: .opacity.animation(wordsOut.animation))
        case .slide(let distance): return .opacity.combined(with: .offset(x: distance))
        case .move(let edge): return .opacity.combined(with: .move(edge: edge))
        case .scale(let scale, let anchor): return .opacity.combined(with: .scale(scale: scale, anchor: anchor))
        }
    }
}

enum FlayerMetrics {
    static let topBarHeight: CGFloat = 52
    static let inspectorWidth: CGFloat = 348
    static let iconButton: CGFloat = 32
    static let iconButtonLarge: CGFloat = 44
    /// Width of the label column in a dialog form.
    static let browserBarHeight: CGFloat = 42
    static let posterWidth: CGFloat = 132
    static let posterWideWidth: CGFloat = 200
    static let liveContentWidth: CGFloat = 820
    static let platformTileWidth: CGFloat = 170
    static let platformBadge: CGFloat = 28
    static let browserTrafficLightClearance: CGFloat = 70
    static let settingsIcon: CGFloat = 22
    /// Width of the leading symbol in a field.
    static let fieldSymbolWidth: CGFloat = 16
    static let settingsValueWidth: CGFloat = 64
    static let rowButton: CGFloat = 26
    static let timeFieldWidth: CGFloat = 110
    /// One field: 34 high for the main input of a dialog or sheet, 30 for search fields and fields in rows.
    static let fieldHeight: CGFloat = 34
    static let compactFieldHeight: CGFloat = 30
    static let formLabelColumn: CGFloat = 92
    static let scrubberHeight: CGFloat = 3
    static let scrubberHoverHeight: CGFloat = 6
    static let minimumWindow = NSSize(width: 640, height: 400)
    static let minimumMiniWindow = NSSize(width: 320, height: 140)

    /// Fixed-width surfaces (inspector, dialogs) widen a little with larger interface text,
    /// at most 25%, so rows keep their labels; smaller text keeps the standard width.
    static func widened(_ width: CGFloat, scale: CGFloat) -> CGFloat {
        width * min(max(scale, 1), 1.25)
    }

    static func inspectorWidth(scale: CGFloat) -> CGFloat {
        widened(inspectorWidth, scale: scale)
    }
}

extension Color {
    /// A colour that differs between the light and dark appearance (resolved by AppKit, so it follows the
    /// colour scheme SwiftUI hands down as well as the window's appearance).
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// View-local mutable state for SwiftUI views under CLT (replacement for @State).
final class FlayerLocal<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}
