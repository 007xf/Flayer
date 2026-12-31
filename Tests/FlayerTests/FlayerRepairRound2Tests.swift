import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Repairs after the second independent check of round 2 (R21 panels as sheets, R4 reading panels, R13 poster variety).
@Suite("Round 2 repairs", .serialized)
@MainActor struct FlayerRepairRound2Tests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer/Flayer")

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Every panel read over the picture asks for the stronger underlay; taking `reading: true` off any of them fails here, so the 4.5:1
    /// arithmetic of the contrast test stays tied to what the panels really draw.
    /// The lists of the player have no panel since 0.8.0: the picture itself goes dark behind them, and
    /// `PlayerRoomTests.theDarkeningCarriesTheTextOnAWhitePicture` holds them to the same 4.5:1.
    @Test func everyReadingPanelAsksForTheStrongerUnderlay() throws {
        for path in ["Overlays/OverlayHostView.swift", "Features/NASBrowserView.swift"] {
            #expect(try Self.source(path).contains("reading: true"), "\(path) must draw its panel with reading: true")
        }
    }

    @Test func aSavePanelHangsFromTheDialogWindow() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        #expect(FlayerDialog.panelHost(keyWindow: nil) == nil)
        guard window.isVisible else { Issue.record("the window was not visible in this host, so the sheet path was not exercised"); return }
        #expect(FlayerDialog.panelHost(keyWindow: window) === window)
        // A hidden window is no host: the panel then falls back to the application-modal path.
        window.orderOut(nil)
        #expect(FlayerDialog.panelHost(keyWindow: window) == nil)
        // The panel itself is not shown here (the save panel service is not available to a test process): the call sites are pinned.
        #expect((try? Self.source("Dialogs/FlayerDialogHost.swift"))?.contains("beginSheetModal(for: host)") == true)
        window.close()
    }

    /// The poster of one title: its composition, mirror and glyph corner. Two posters that share the composition must still differ in
    /// the mirror or the corner often enough that a wall does not repeat itself.
    @Test func sameCompositionNeighboursAreNotIdentical() {
        var identical = 0, same = 0
        let titles = (0..<400).map { "Title number \($0)" }
        for pair in zip(titles, titles.dropFirst()) {
            let a = GeneratedPosterRenderer.variant(forSeed: pair.0), b = GeneratedPosterRenderer.variant(forSeed: pair.1)
            if a.composition == b.composition { same += 1; if a == b { identical += 1 } }
        }
        #expect(same > 0)
        #expect(Double(identical) / Double(same) < 0.4, "\(identical) of \(same) same-composition neighbours look the same")
    }
}
