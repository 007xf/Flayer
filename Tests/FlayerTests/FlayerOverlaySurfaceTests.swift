import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Stage C4, lane B: dialogs, in-window sheets, the palette and quick search, error and progress cards.
@Suite("Flayer overlay surfaces")
@MainActor
struct FlayerOverlaySurfaceTests {
    private static let sources = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Flayer")

    private static func text(_ path: String) -> String {
        (try? String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    @Test func dialogsHaveTwoWidthsAndEveryPromptUsesThem() {
        #expect(FlayerMetrics.dialogWidth == 480)
        #expect(FlayerMetrics.dialogWideWidth == 560)
        let prompts = Self.text("Model/FlayerInputPrompts.swift")
        #expect(!prompts.isEmpty)
        // No loose number as a dialog width: every call names one of the two tokens (or takes the default).
        #expect(prompts.range(of: #"FlayerDialog\.run\(window: window, width: \d"#, options: .regularExpression) == nil)
    }

    @Test func aDialogIsAsTallAsItsContent() {
        // The sheet's title bar adds no band under the content: the fitting height is the content's own.
        let hosting = FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: Color.clear.frame(height: 100))
        #expect(hosting.fittingSize.height == 100)
        #expect(hosting.fittingSize.width == FlayerMetrics.widened(FlayerMetrics.dialogWidth, scale: FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize)))
    }

    @Test func anErrorIsANoticeOnTheSurfaceAndACardOverVideo() {
        #expect(ErrorCard.usesNotice(.surface))
        #expect(!ErrorCard.usesNotice(.onVideo))
    }

    @Test func returnRetriesOnlyFromTheOverVideoCardWithNoOverlayOpen() {
        // Over video, nothing open: Return is 重试.
        #expect(ErrorCard.retryIsDefault(overlay: .none, isNotice: false))
        // Any overlay owns Return (the URL overlay's 打开, the search field's submit).
        for overlay: FlayerOverlay in [.openURL, .palette, .translate, .favorites, .subtitleBrowser] {
            #expect(!ErrorCard.retryIsDefault(overlay: overlay, isNotice: false), "\(overlay)")
        }
        // The home / detail notice shares its window with those overlays and never takes Return.
        #expect(!ErrorCard.retryIsDefault(overlay: .none, isNotice: true))
        #expect(!ErrorCard.retryIsDefault(overlay: .openURL, isNotice: true))
    }

    @Test func listRowsAreSingleLineAt34() {
        #expect(FlayerMetrics.paletteRowHeightSingleLine == FlayerMetrics.rowHeight)
        #expect(FlayerMetrics.rowHeight == 34)
        #expect(FlayerMetrics.overlaySearchText == FlayerTextStyle.title.baseSize)
    }

    @Test func theLaneFilesUseOnlyTheSurfaceTypeStylesAndNamedRadii() {
        let files = ["Dialogs/FlayerDialogHost.swift", "Dialogs/FlayerDialogForms.swift", "Dialogs/FlayerShaderChainDialog.swift",
                     "Overlays/OverlayHostView.swift", "Overlays/TranslateSheet.swift", "Overlays/CommandPaletteView.swift",
                     "Overlays/FlayerOverlaySurfaces.swift", "Features/QuickSearchView.swift", "Features/BrowserPanels.swift"]
        for file in files {
            let source = Self.text(file)
            #expect(!source.isEmpty, "\(file)")
            for forbidden in ["flayerFont(.caption)", "flayerFont(.callout)", "flayerFont(.body)", "flayerFont(.headline)", "FlayerRadius.lg", "FlayerRadius.xl",
                              "FlayerRadius.xs", "FlayerRadius.xxs", "fillSubtle"] {
                #expect(!source.contains(forbidden), "\(file) uses \(forbidden)")
            }
        }
    }
}
