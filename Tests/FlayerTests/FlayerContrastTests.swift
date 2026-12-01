import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// WCAG contrast of the token pairs that carry text or icons, resolved the way the screen does: surface tokens are
/// dynamic system colours resolved through NSAppearance; on-video tokens are white over the HUD fill composited over
/// the worst-case frames (pure white and pure black).
@Suite("Palette contrast")
struct FlayerContrastTests {
    struct RGB: Equatable {
        var r: Double, g: Double, b: Double, a: Double

        func over(_ background: RGB) -> RGB {
            RGB(r: r * a + background.r * (1 - a), g: g * a + background.g * (1 - a), b: b * a + background.b * (1 - a), a: 1)
        }

        var luminance: Double {
            func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        }

        static let white = RGB(r: 1, g: 1, b: 1, a: 1)
        static let black = RGB(r: 0, g: 0, b: 0, a: 1)
    }

    static func ratio(_ a: RGB, _ b: RGB) -> Double {
        let (hi, lo) = (max(a.luminance, b.luminance), min(a.luminance, b.luminance))
        return (hi + 0.05) / (lo + 0.05)
    }

    static func resolve(_ color: NSColor, _ name: NSAppearance.Name) -> RGB {
        var out = RGB(r: 0, g: 0, b: 0, a: 1)
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB) ?? .black
            out = RGB(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
        }
        return out
    }

    static func resolve(_ color: Color, _ name: NSAppearance.Name) -> RGB { resolve(NSColor(color), name) }

    static let appearances: [(String, NSAppearance.Name)] = [
        ("light", .aqua), ("dark", .darkAqua),
        ("light+contrast", .accessibilityHighContrastAqua), ("dark+contrast", .accessibilityHighContrastDarkAqua),
    ]

    @Test func surfaceTextMeetsWCAGOnBackgroundAndPanel() {
        let P = FlayerPalette.Surface.self
        var table: [String] = []
        for (label, name) in Self.appearances {
            for (surfaceName, surface) in [("background", P.nsBackground), ("panel", P.nsPanel)] {
                let bg = Self.resolve(surface, name)
                for (tokenName, token, minimum) in [("text", P.nsText, 4.5), ("textSecondary", P.nsTextSecondary, 4.5), ("textTertiary", P.nsTextTertiary, 4.5)] {
                    let fg = Self.resolve(token, name).over(bg)
                    let r = Self.ratio(fg, bg)
                    table.append("\(label) \(tokenName) on \(surfaceName): \(String(format: "%.2f", r))")
                    #expect(r >= minimum, "\(label): \(tokenName) on \(surfaceName) is \(r), needs \(minimum)")
                }
            }
        }
        print(table.joined(separator: "\n"))
    }

    /// The colour wash behind the top of the home screen is the hero's blurred poster at `homeWashOpacity`, graded to a mean
    /// luminance of `homeBackdropTargetLuminance`. The strongest case for dark text is the wash with the lowest luminance the grade
    /// leaves, for light text the highest; this measures a neutral wash at the target luminance, which every graded picture
    /// averages to, and prints the extremes (black and white) for the record.
    @Test func tertiaryTextMeetsFourPointFiveOnTheStrongestColourWash() {
        let P = FlayerPalette.Surface.self
        let opacity = FlayerMetrics.homeWashOpacity
        let target = FlayerMetrics.homeBackdropTargetLuminance
        for (label, name) in Self.appearances {
            let background = Self.resolve(P.nsBackground, name)
            let gray = RGB(r: target, g: target, b: target, a: opacity)
            let wash = gray.over(background)
            for (tokenName, token) in [("textSecondary", P.nsTextSecondary), ("textTertiary", P.nsTextTertiary)] {
                let fg = Self.resolve(token, name).over(wash)
                let r = Self.ratio(fg, wash)
                print("\(label) \(tokenName) on the wash (luminance \(target)): \(String(format: "%.2f", r))")
                #expect(r >= 4.5, "\(label): \(tokenName) on the colour wash is \(r), needs 4.5")
            }
            for (extreme, colour) in [("black", RGB.black), ("white", RGB.white)] {
                let washed = RGB(r: colour.r, g: colour.g, b: colour.b, a: opacity).over(background)
                let fg = Self.resolve(P.nsTextTertiary, name).over(washed)
                print("\(label) textTertiary on a \(extreme) wash (extreme, not asserted): \(String(format: "%.2f", Self.ratio(fg, washed)))")
            }
        }
    }

    @Test func warningTextMeetsFourPointFiveOnQuietFillsInBothAppearances() {
        let P = FlayerPalette.Surface.self
        for (label, name) in Self.appearances {
            let increased = label.hasSuffix("contrast")
            let fg = Self.resolve(FlayerPalette.warningText, name)
            for (surfaceName, surface) in [("background", P.nsBackground), ("panel", P.nsPanel)] {
                let base = Self.resolve(surface, name)
                let quiet = Self.resolve(FlayerPalette.color(.quietFill, family: .surface, increasedContrast: increased), name).over(base)
                let rBase = Self.ratio(fg, base)
                let rQuiet = Self.ratio(fg, quiet)
                print("\(label) warningText on \(surfaceName): \(String(format: "%.2f", rBase)), on quietFill: \(String(format: "%.2f", rQuiet))")
                #expect(rBase >= 4.5, "\(label): warningText on \(surfaceName) is \(rBase), needs 4.5")
                #expect(rQuiet >= 4.5, "\(label): warningText on \(surfaceName) quietFill is \(rQuiet), needs 4.5")
            }
        }
    }

    @Test func badgeTextMeetsFourPointFiveOnTintedBadgeFillsInBothAppearances() {
        let P = FlayerPalette.Surface.self
        let opacity = FlayerBadge.tintFillOpacity
        let pairs: [(String, Color, Color)] = [
            ("warningText", FlayerPalette.warningText, FlayerPalette.warning),
            ("successText", FlayerPalette.successText, FlayerPalette.success),
        ]
        for (label, name) in Self.appearances {
            let increased = label.hasSuffix("contrast")
            let selected = Self.resolve(FlayerPalette.color(.selectedFill, family: .surface, increasedContrast: increased), name)
            for (surfaceName, surface) in [("background", P.nsBackground), ("panel", P.nsPanel)] {
                let base = Self.resolve(surface, name)
                let grounds: [(String, RGB)] = [
                    (surfaceName, base),
                    ("\(surfaceName)+selectedFill", selected.over(base)),
                ]
                for (groundName, ground) in grounds {
                    for (tokenName, fgColor, tintColor) in pairs {
                        let tint = Self.resolve(tintColor, name)
                        let badgeBg = RGB(r: tint.r, g: tint.g, b: tint.b, a: opacity).over(ground)
                        let fg = Self.resolve(fgColor, name).over(badgeBg)
                        let r = Self.ratio(fg, badgeBg)
                        print("\(label) \(tokenName) on \(groundName) badge fill: \(String(format: "%.2f", r))")
                        #expect(r >= 4.5, "\(label): \(tokenName) on \(groundName) badge fill is \(r), needs 4.5")
                    }
                }
            }
        }
    }

    @Test func accentIconsMeetThreeToOneOnSurfaces() {
        for (label, name) in Self.appearances where label == "light" || label == "dark" {
            for surface in [FlayerPalette.Surface.nsBackground, FlayerPalette.Surface.nsPanel] {
                let bg = Self.resolve(surface, name)
                let r = Self.ratio(Self.resolve(FlayerPalette.Surface.nsAccent, name), bg)
                print("\(label) accent on surface: \(String(format: "%.2f", r))")
                #expect(r >= 3.0, "\(label): accent icon on surface is \(r)")
            }
        }
    }

    @Test func onVideoTextMeetsWCAGOnTheHUDFillOverWorstCaseFrames() {
        let fill = RGB(r: 0, g: 0, b: 0, a: FlayerPalette.OnVideo.hudUnderlayOpacity)
        for increased in [false, true] {
            for (frameName, frame) in [("white", RGB.white), ("black", RGB.black)] {
                let bg = fill.over(frame)
                let levels: [(String, Double, Double)] = [("text", 1, 4.5),
                    ("textSecondary", FlayerPalette.textOpacity(.secondary, increasedContrast: increased), 4.5),
                    ("textTertiary", FlayerPalette.textOpacity(.tertiary, increasedContrast: increased), 3.0)]
                for (name, alpha, minimum) in levels {
                    let fg = RGB(r: 1, g: 1, b: 1, a: alpha).over(bg)
                    let r = Self.ratio(fg, bg)
                    print("on-video \(increased ? "increased " : "")\(name) over HUD on \(frameName) frame: \(String(format: "%.2f", r))")
                    #expect(r >= minimum, "\(name) over the HUD fill on a \(frameName) frame (increased contrast \(increased)) is \(r), needs \(minimum)")
                }
            }
        }
    }

    @Test func onVideoPrimaryTextOnTheOpaqueFallbackPanel() {
        let panel = Self.resolve(FlayerPalette.OnVideo.solidPanel, .darkAqua)
        for (alpha, minimum) in [(1.0, 4.5), (FlayerPalette.textOpacity(.secondary, increasedContrast: false), 4.5), (FlayerPalette.textOpacity(.tertiary, increasedContrast: false), 3.0)] {
            let r = Self.ratio(RGB(r: 1, g: 1, b: 1, a: alpha).over(panel), panel)
            #expect(r >= minimum)
        }
    }

    @Test func onVideoTextLevelsKeepTheSpecifiedOpacities() {
        #expect(FlayerPalette.textOpacity(.secondary, increasedContrast: false) == 0.72)
        #expect(FlayerPalette.textOpacity(.tertiary, increasedContrast: false) == 0.50)
        #expect(FlayerPalette.textOpacity(.disabled, increasedContrast: false) == 0.30)
        #expect(FlayerPalette.textOpacity(.secondary, increasedContrast: true) == 0.86)
        #expect(FlayerPalette.textOpacity(.tertiary, increasedContrast: true) == 0.72)
        #expect(FlayerPalette.textOpacity(.disabled, increasedContrast: true) == 0.50)
    }

    /// Reading panels over video (drive browser, quick search, palette, in-window sheets, inspector) over a pure white picture
    /// with nothing dimming it (the inspector has no scrim): the picture, the panel underlay, the stand-in's 6 % lift (the
    /// material's contribution is not modelled, so this is the conservative flat case), and the selected row's 12 % fill under
    /// the text. Primary and secondary text need 4.5:1; the HUD underlay (0.70) is shown for comparison and not asserted.
    @Test func readingPanelsHoldFourPointFiveOverAWhitePicture() {
        func background(underlay: Double, rowFill: Double) -> RGB {
            let panel = RGB(r: 0, g: 0, b: 0, a: underlay).over(.white)
            let lifted = RGB(r: 1, g: 1, b: 1, a: 0.06).over(panel)
            return RGB(r: 1, g: 1, b: 1, a: rowFill).over(lifted)
        }
        for (rowName, rowFill) in [("plain row", 0.0), ("selected row", 0.12)] {
            for (levelName, alpha) in [("primary", 1.0), ("secondary", FlayerPalette.textOpacity(.secondary, increasedContrast: false))] {
                let hud = background(underlay: FlayerPalette.OnVideo.hudUnderlayOpacity, rowFill: rowFill)
                let panel = background(underlay: FlayerPalette.OnVideo.panelUnderlayOpacity, rowFill: rowFill)
                let before = Self.ratio(RGB(r: 1, g: 1, b: 1, a: alpha).over(hud), hud)
                let after = Self.ratio(RGB(r: 1, g: 1, b: 1, a: alpha).over(panel), panel)
                print("reading panel over white, \(rowName), \(levelName): HUD underlay \(String(format: "%.2f", before)), panel underlay \(String(format: "%.2f", after))")
                #expect(after >= 4.5, "\(levelName) on a \(rowName) over a white picture is \(after), needs 4.5")
            }
        }
        #expect(FlayerPalette.OnVideo.panelUnderlayOpacity > FlayerPalette.OnVideo.hudUnderlayOpacity)
    }
}
