import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The restyled live browser, drive browser and inspector (design stage C4): sizes named by the specification and the rules
/// that keep these surfaces on the shared components.
@Suite("Browser surfaces", .serialized)
@MainActor struct BrowserSurfaceTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer/Flayer")

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func fitting<V: View>(_ view: V, width: CGFloat) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test func theSpecifiedColumnsAndCards() {
        #expect(FlayerMetrics.liveStartColumnWidth == 920)
        #expect(FlayerMetrics.liveStartTextWidth == 640)
        #expect(FlayerMetrics.livePlatformCardMinimum == 200)
        #expect(FlayerMetrics.livePlatformCardHeight == 52)
        #expect(FlayerMetrics.livePlatformCardGap == 12)
        #expect(FlayerMetrics.driveFormColumnWidth == 420)
        // The drive browser keeps its fixed size.
        #expect(FlayerMetrics.driveBrowserWidth == 860 && FlayerMetrics.driveBrowserHeight == 560 && FlayerMetrics.driveSidebarWidth == 220)
    }

    @Test func theLoadErrorViewIsTheComposedEmptyBlock() {
        // The error view is adaptive (R29): in the full page area it shows the large block, whose height is measured here; the view itself
        // fills its container, so it has no fitting height of its own.
        let size = fitting(FlayerEmptyState(symbol: "wifi.exclamationmark", title: "Cannot find this site", message: "https://example.com/room",
                                            actionTitle: "Reload", action: {}, scale: .large, textMaxWidth: FlayerMetrics.liveErrorTextWidth), width: 600)
        #expect(size.height >= FlayerMetrics.emptyTileLarge + 34, "the glyph square, the text and the capsule: \(size)")
    }

    @Test func theLoadErrorHasItsOwnSnapshotSurface() {
        #expect(FlayerRenderSurfaces.all.map(\.name).contains("live-browser-error"))
    }

    @Test func theDriveBrowserUsesPosterTilesAndNoOldCard() throws {
        let nas = try Self.source("Features/NASBrowserView.swift")
        #expect(nas.contains("FlayerPosterTile(") && !nas.contains("FlayerCard("))
        #expect(!nas.contains("aspectRatio: wide"), "继续观看 is 2:3 like the library")
        #expect(!(try Self.source("DesignSystem/FlayerComponents.swift")).contains("struct FlayerCard"))
    }

    @Test func browserFilesUseOnlyTheNamedRadiiAndTextStyles() throws {
        for file in ["Features/LiveBrowserWindow.swift", "Features/NASBrowserView.swift", "Features/BrowserSurfaceViews.swift",
                     "Inspector/InspectorView.swift", "Inspector/PictureEffectViews.swift"] {
            let text = try Self.source(file)
            for token in ["FlayerRadius.xxs", "FlayerRadius.xs", "FlayerRadius.lg", "FlayerRadius.xl", "FlayerRadius.transport"] {
                #expect(!text.contains(token), "\(file) uses \(token)")
            }
            #expect(!text.contains(".flayerFont(.micro"), "\(file): micro is for badges and the HUD")
            // The inspector's own header keeps `title`; every other heading here is sectionTitle.
            if !file.hasPrefix("Inspector/") { #expect(!text.contains(".flayerFont(.title)"), "\(file): headings are sectionTitle") }
        }
    }

    @Test func inspectorLinksAreCompactCapsules() throws {
        let text = try Self.source("Inspector/InspectorView.swift")
        #expect(text.contains("FlayerPillButton(title: FL(\"全部重置\")"))
        #expect(!text.contains("foregroundStyle(FlayerPalette.accent)))"), "no accent text links in the inspector")
    }
}
