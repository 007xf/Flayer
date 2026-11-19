import AppKit
import Testing
@testable import Flayer

@MainActor
@Suite("Player window appearance")
struct FlayerWindowAppearanceTests {
    @Test func windowIsDarkOnlyWhileMediaIsLoaded() {
        #expect(FlayerWindowController.windowAppearance(showsMedia: true)?.name == .darkAqua)
        #expect(FlayerWindowController.windowAppearance(showsMedia: false) == nil)
    }

    @Test func subtitlesClearTheTransportAtEveryWidth() {
        for width in [480.0, 640, 900, 1280, 2000] {
            let clearance = FlayerMetrics.transportClearance(windowWidth: width)
            let bar = width - 32 < FlayerMetrics.transportSingleRowBreakpoint ? FlayerMetrics.transportHeight : FlayerMetrics.transportRowHeight + 16
            #expect(clearance >= bar + FlayerSpace.chromeInset, "width \(width)")
        }
    }

    @Test func increasedContrastStepsTheQuietSurfaceTokensUp() {
        for role in [FlayerToken.Role.textSecondary, .textTertiary, .hairline, .fillHover] {
            #expect(FlayerPalette.color(role, family: .surface, increasedContrast: true)
                    != FlayerPalette.color(role, family: .surface, increasedContrast: false), "\(role)")
        }
    }
}
