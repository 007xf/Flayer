import SwiftUI
import Testing
@testable import Flayer

/// Pieces of the design system shared by the front-end lanes of C4 round 2.
@Suite("Flayer shared pieces")
struct FlayerSharedPiecesTests {
    @Test func largeEmptyStateStartsAtFourEightyByThreeTwenty() {
        #expect(FlayerEmptyState.isLarge(CGSize(width: 480, height: 320)))
        #expect(FlayerEmptyState.isLarge(CGSize(width: 860, height: 560)))
        #expect(!FlayerEmptyState.isLarge(CGSize(width: 479, height: 400)))
        #expect(!FlayerEmptyState.isLarge(CGSize(width: 640, height: 319)))
        #expect(FlayerMetrics.emptyTileLarge == 56 && FlayerRadius.emptyTileLarge == 16)
    }

    @Test func sidebarBackgroundIsTheBehindWindowSidebarMaterial() {
        let view = SidebarEffectView.makeView()
        #expect(view.material == .sidebar && view.blendingMode == .behindWindow && view.state == .followsWindowActiveState)
    }
}
