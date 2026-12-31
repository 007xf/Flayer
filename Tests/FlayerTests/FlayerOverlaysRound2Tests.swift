import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Stage C4 round 2, overlays lane (R15 to R23).
@Suite("Flayer overlays round 2", .serialized)
@MainActor
struct FlayerOverlaysRound2Tests {
    private static let sources = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Flayer")

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.sources.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: R15

    @Test func choiceMenuSpeaksItsLabelAndItsCurrentValue() {
        let menu = FlayerChoiceMenu(label: "格式", selection: .constant(2), items: [(1, "MP4 视频"), (2, "M4A 音频"), (3, "WAV 音频")])
        #expect(menu.accessibility == FlayerChoiceAccessibility(label: "格式", current: "M4A 音频"))
        #expect(menu.accessibility.label == "格式")
        #expect(menu.accessibility.value == "M4A 音频")
    }

    @Test func singleValueDisplaySpeaksItsLabelAndValueToo() {
        let single = FlayerChoiceMenu(label: "格式", selection: .constant(1), items: [(1, "MKV 原始流")])
        #expect(single.accessibility.label == "格式")
        #expect(single.accessibility.value == "MKV 原始流")
        // The source applies exactly these two modifiers on both branches.
        let text = (try? source("Overlays/FlayerOverlaySurfaces.swift")) ?? ""
        #expect(text.components(separatedBy: ".accessibilityLabel(spoken.label)").count == 3)
        #expect(text.components(separatedBy: ".accessibilityValue(spoken.value)").count == 3)
    }

    // MARK: R16 and R22

    @Test func inspectorScrollIndicatorsAreAutomatic() throws {
        let text = try source("Inspector/InspectorView.swift")
        #expect(!text.contains(".scrollIndicators(.never)"))
        #expect(text.contains(".scrollIndicators(.automatic)"))
    }

    @Test func paletteAndQuickSearchTakeFocusWithoutATimedDelay() throws {
        for file in ["Overlays/CommandPaletteView.swift", "Features/QuickSearchView.swift"] {
            let text = try source(file)
            #expect(!text.contains("asyncAfter"), "\(file) still focuses through a timed delay")
            #expect(!text.contains("Task.sleep"), "\(file) still focuses through a sleep")
            #expect(text.contains(".takesKeys($focused)"), "\(file) takes the keys when it appears")
        }
        // Both ask through this one: the next turn of the main queue, and no time to wait for.
        let shared = try source("DesignSystem/FlayerComponents.swift")
        let start = try #require(shared.range(of: "func takesKeys(")?.lowerBound)
        let body = try #require(shared[start...].range(of: "\n    }\n").map { shared[start ..< $0.lowerBound] })
        #expect(body.contains("onAppear { DispatchQueue.main.async { focus.wrappedValue = true } }"), "takesKeys focuses on appear")
        #expect(!body.contains("asyncAfter") && !body.contains("Task.sleep"), "takesKeys waits for a time")
    }

    // MARK: R17

    @Test func noParentDialogHidesItsThreeWindowButtons() async {
        _ = NSApplication.shared
        var seen: [Bool] = []
        let value: Int? = await FlayerDialog.run(window: nil, presented: { panel in
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                seen.append(panel.standardWindowButton(kind)?.isHidden ?? true)
            }
            panel.close()
        }) { _ in Color.clear.frame(width: 100, height: 40) }
        #expect(value == nil)
        #expect(seen == [true, true, true])
    }

    @Test func dialogsOwnWindowClosingFinishesWithNilOnce() async {
        _ = NSApplication.shared
        var finish: ((Int?) -> Void)?
        let value: Int? = await FlayerDialog.run(window: nil, presented: { $0.close() }) { done in
            finish = done
            return Color.clear.frame(width: 100, height: 40)
        }
        #expect(value == nil)
        finish?(7)   // a late button press after the dialog is gone must do nothing (a second resume would trap)
        finish?(nil)
    }

    @Test func parentWindowClosingUnderASheetReturnsTheAwaitingTaskOnce() async {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFront(nil)
        var asSheet = false
        var finish: ((Int?) -> Void)?
        let value: Int? = await FlayerDialog.run(window: parent, presented: { panel in
            asSheet = panel.sheetParent === parent
            parent.close()
            parent.close()   // a second close
        }) { done in
            finish = done
            return Color.clear.frame(width: 100, height: 40)
        }
        #expect(value == nil)
        finish?(3)
        // Where the host cannot show the window the dialog takes the panel path; either way the task has returned.
        if !asSheet { Issue.record("the parent window was not visible in this host, so the sheet path was not exercised") }
    }

    @Test func gateResumesExactlyOnce() async {
        var ended = 0
        let gate = FlayerDialogGate<Int> { ended += 1 }
        let value: Int? = await withCheckedContinuation { continuation in
            gate.start(continuation)
            gate.finish(5)
            gate.finish(6)
            gate.finish(nil)
        }
        #expect(value == 5)
        #expect(gate.resumeCount == 1)
        #expect(ended == 1)
    }

    // MARK: R19

    @Test func propertiesFollowTheApplicationLanguageNotTheSystemLocale() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(!FlayerFileFacts.size(0).contains("Zero"))
            #expect(!FlayerFileFacts.size(0).contains("zero"))
            #expect(FlayerFileFacts.date(date).contains("年"), "the date reads 年月日: \(FlayerFileFacts.date(date))")
            #expect(FlayerFileFacts.kind(extension: "mkv", type: .movie) == "MKV 视频")
            #expect(FlayerFileFacts.kind(extension: "mp3", type: .audio) == "MP3 音频")
            #expect(!(FlayerFileFacts.kind(extension: "mkv", type: .movie) ?? "").contains("File"))
            #expect(FlayerFileFacts.locale.identifier == "zh-Hans")
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(!FlayerFileFacts.date(date).contains("年"))
            #expect(FlayerFileFacts.locale.identifier == "en")
            #expect(FlayerFileFacts.kind(extension: "mkv", type: .movie) == "MKV Video")
        }
        #expect(FlayerFileFacts.kind(extension: "", type: nil) == nil)
    }

    // MARK: R20

    @Test func cutRowsCarryTheFullTextAsATooltipAndAValue() throws {
        #expect(FlayerFullText.help("/Volumes/NAS/电影/一个很长的路径/文件.mkv") == "/Volumes/NAS/电影/一个很长的路径/文件.mkv")
        #expect(FlayerFullText.help("  ") == nil)
        #expect(FlayerFullText.help(nil) == nil)
        for file in ["Overlays/CommandPaletteView.swift", "Features/QuickSearchView.swift"] {
            #expect(try source(file).contains(".flayerFullText("), "\(file) rows carry the full text")
        }
        // The capture-folder path in the settings is cut in the middle too: it carries the full abbreviated path.
        let settings = try source("Settings/FlayerSettingsPanes.swift")
        // Since round 3 the row is its own view (CaptureLocationRow): the pane hands it the abbreviated path and the row puts that
        // same string on the cut text.
        #expect(settings.contains("let abbreviated = (folder.path as NSString).abbreviatingWithTildeInPath"), "the capture folder path is abbreviated once")
        #expect(settings.contains("CaptureLocationRow(path: abbreviated"), "the row gets the abbreviated path")
        #expect(settings.contains("Text(verbatim: path)") && settings.contains(".flayerFullText(path)"), "the capture folder path carries its full text")
    }

    // MARK: R23

    @Test func paletteIndexIsRebuiltWhenTheLanguageOrTheBindingsChange() throws {
        let catalog = try CommandCatalog()
        CommandPaletteIndex.cache = nil
        FlayerL10n.$override.withValue(.zhHans) {
            _ = CommandPaletteIndex.items(for: catalog.entries)
            let first = CommandPaletteIndex.buildCount
            _ = CommandPaletteIndex.items(for: catalog.entries)
            #expect(CommandPaletteIndex.buildCount == first, "same inputs are served from the cache")
            FlayerL10n.$override.withValue(.en) {
                _ = CommandPaletteIndex.items(for: catalog.entries)
                #expect(CommandPaletteIndex.buildCount == first + 1, "a language change builds the index again")
            }
            let afterLanguage = CommandPaletteIndex.buildCount
            _ = CommandPaletteIndex.items(for: catalog.entries)
            #expect(CommandPaletteIndex.buildCount == afterLanguage + 1, "back to the first language builds again, not stale English")
            let settled = CommandPaletteIndex.buildCount
            FlayerKeyBindings.shared.load(entries: catalog.entries)
            _ = CommandPaletteIndex.items(for: catalog.entries)
            #expect(CommandPaletteIndex.buildCount == settled + 1, "a key-binding revision builds the index again")
        }
    }
}
