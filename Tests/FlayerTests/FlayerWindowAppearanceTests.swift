import AppKit
import Testing
@testable import Flayer

@MainActor
@Suite("Player window appearance")
struct FlayerWindowAppearanceTests {
    /// The room is as dark as the film: white text on the film's ground, whatever the system appearance is.
    @Test func windowIsDarkWithAndWithoutMedia() {
        #expect(FlayerWindowController.windowAppearance?.name == .darkAqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        for showsMedia in [true, false] {
            window.appearance = nil
            FlayerWindowController.configureWindow(window, showsMedia: showsMedia)
            #expect(window.appearance?.name == .darkAqua)
        }
        #expect(FlayerCanvasView.canvasColor(showsMedia: true) == .black)
        #expect(FlayerCanvasView.canvasColor(showsMedia: false) == RoomInk.empty(dark: true).color)
    }

    @Test func subtitlesClearTheTransportAtEveryWidth() {
        for width in [480.0, 640, 900, 1280, 2000] {
            let clearance = FlayerMetrics.transportClearance(windowWidth: width)
            // The line is the highest of the controls at the lower edge.
            #expect(clearance == RoomMetrics.playerLineTop + 8, "width \(width)")
        }
    }

    /// A wide film in a small window (773 × 323): there the lift ended below the line, in the darkest part of the shade under the controls.
    @Test func subtitlesGoAboveTheLineInALowWindowToo() {
        for height in [CGFloat(310), 323, 360, 435, 560, 900, 1440] {
            let lift = FlayerWindowController.subtitleLift(width: 773, height: height)
            #expect(lift / 100 * height >= RoomMetrics.playerLineTop, "height \(height): \(lift)")
            #expect(lift <= 40, "height \(height): \(lift)")
        }
        #expect(FlayerWindowController.subtitleLift(width: 480, height: 200) == 0)
    }

    @Test func increasedContrastStepsTheQuietSurfaceTokensUp() {
        for role in [FlayerToken.Role.textSecondary, .textTertiary, .hairline, .fillHover] {
            #expect(FlayerPalette.color(role, family: .surface, increasedContrast: true)
                    != FlayerPalette.color(role, family: .surface, increasedContrast: false), "\(role)")
        }
    }
}
