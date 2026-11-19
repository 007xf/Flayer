import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Layout round 2, lane dialogs-overlays: D3 (dialogs widen before they use a pop-up), D6 (quick search hints), D9 (utility panel
/// height), D14 (destination paths), D19 (palette rows), D20 (ja frame-export sentence).
@MainActor
@Suite("Round 2: dialogs, overlays and panels")
struct FlayerRound2DialogLaneTests {
    private let languages = FlayerL10n.Language.allCases

    private func host<V: View>(_ view: V, width: CGFloat) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    // MARK: D3 - a dialog widens to its wide width before a bar becomes a pop-up

    @Test func theWidthARuleAsksForFollowsTheBarsAndNeverExceedsTheCap() {
        // A bar across the form needs its natural width and the dialog padding.
        #expect(FlayerDialogWidth.wanted(fullBar: 0, labelledBar: 0, labelWidest: 0, scale: 1) == 0)
        #expect(FlayerDialogWidth.wanted(fullBar: 400, labelledBar: 0, labelWidest: 0, scale: 1) == 448)
        // A bar beside a label also needs the label column (92 at least).
        #expect(FlayerDialogWidth.wanted(fullBar: 0, labelledBar: 300, labelWidest: 60, scale: 1) == 300 + 92 + FlayerSpace.md + 48)
        #expect(FlayerDialogWidth.wanted(fullBar: 0, labelledBar: 300, labelWidest: 120, scale: 1) == 300 + 120 + FlayerSpace.md + 48)
        // The widest of the two decides.
        #expect(FlayerDialogWidth.wanted(fullBar: 480, labelledBar: 300, labelWidest: 60, scale: 1) == 528)
        // Widening: never narrower than now, never beyond the cap.
        #expect(FlayerDialogWidth.widened(from: 480, wanted: 448, cap: 560) == 480)
        #expect(FlayerDialogWidth.widened(from: 480, wanted: 520, cap: 560) == 520)
        #expect(FlayerDialogWidth.widened(from: 480, wanted: 700, cap: 560) == 560)
    }

    private func shutdownWidth() -> CGFloat {
        FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: FlayerShutdownTaskDialog(minutes: 30) { _ in }).fittingSize.width
    }

    @Test func theShutdownDialogWidensInTheLanguagesThatNeedItAndChineseKeepsItsWidth() {
        FlayerL10n.$override.withValue(.zhHans) { #expect(shutdownWidth() == FlayerMetrics.dialogWidth) }
        for language in languages where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                let width = shutdownWidth()
                #expect(width >= FlayerMetrics.dialogWidth && width <= FlayerMetrics.dialogWideWidth, "\(language.rawValue): \(width)")
                // The mode bar is wide enough in one line whenever the dialog could be widened to hold it.
                let titles = [FL("在指定时间"), FL("无操作一段时间后"), FL("取消定时")]
                let natural = FlayerFit.segmentedNaturalWidth(titles: titles)
                if natural + FlayerSpace.xl * 2 <= FlayerMetrics.dialogWideWidth {
                    #expect(natural <= width - FlayerSpace.xl * 2, "\(language.rawValue): the bar needs \(natural) in a dialog of \(width)")
                }
            }
        }
        // German is the case of the review: the bar needs about 40 pt more than the standard dialog has.
        FlayerL10n.$override.withValue(.de) { #expect(shutdownWidth() > FlayerMetrics.dialogWidth) }
    }

    // MARK: D14 - a destination path is at most two lines, cut in the middle

    private func destinationHeight(_ url: URL) -> CGFloat {
        host(FlayerForm { FlayerDestinationRow(label: FL("保存到"), url: .constant(url), isFolder: true) }, width: 432).fittingSize.height
    }

    @Test func aDestinationFolderTakesAtMostTwoLinesInEveryLanguage() {
        let long = URL(fileURLWithPath: "/Volumes/Media Library/Films and Series/Documentaries/Alpine Trail Collection/Season 1/Extras/.render-work/Alpine Trail 4K")
        let short = URL(fileURLWithPath: "/Volumes/Media/Movies")
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let one = destinationHeight(short), two = destinationHeight(long)
                // Two lines of the body style at most: more than one line but never three.
                let line = FlayerFit.nsFont(.surfaceBody).boundingRectForFont.height
                #expect(two <= one + line + 2, "\(language.rawValue): \(one) -> \(two)")
            }
        }
    }

    // MARK: D6 - a hint that is the same on every row is one line

    private func quickRow(_ title: String, hint: String?, uniform: Bool = false, path: Bool = false) -> QuickSearchRow {
        QuickSearchRow(item: QuickSearchItem(id: title, title: title, subtitle: hint, subtitleIsPath: path, subtitleIsUniform: uniform, symbol: "film", action: { _ in }),
                       isSelected: false, action: {})
    }

    @Test func aUniformHintNeverMakesARowTallerAndAPathStaysOneLine() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let hint = FL("粘贴该平台直播间网址即可原生播放")
                let bare = host(quickRow("Bilibili", hint: nil), width: 440).fittingSize.height
                #expect(host(quickRow("Bilibili", hint: hint, uniform: true), width: 440).fittingSize.height == bare, "\(language.rawValue) uniform")
                #expect(host(quickRow("Bilibili", hint: FL("例如 davs://nas.local/影片/"), path: true), width: 440).fittingSize.height == bare, "\(language.rawValue) example")
                // A hint that differs per row may take two lines, but the row is never cut: its height covers them.
                #expect(host(quickRow("Bilibili", hint: hint), width: 440).fittingSize.height >= bare)
            }
        }
    }

    @Test func theQuickSearchHintYieldsToTheTitleWithTheRuleOfTheSharedColumn() {
        // The column the row uses is the shared one: at least 120, at most 45 % of the row, and nil (no hint) when the title would be cut.
        #expect(FlayerFit.hintColumnWidth(titleWidth: 150, hintWidth: 400, available: 420) == 420 * 0.45)
        #expect(FlayerFit.hintColumnWidth(titleWidth: 300, hintWidth: 400, available: 420) == nil)
        #expect(FlayerFit.hintColumnWidth(titleWidth: 120, hintWidth: 90, available: 420) == 90)
    }

    // MARK: D19 - the palette's alias is one line

    @Test func everyPaletteRowIsOneLineHighInEveryLanguage() throws {
        let catalog = try CommandCatalog()
        for language in [FlayerL10n.Language.ru, .de, .fr, .ja, .zhHans] {
            FlayerL10n.$override.withValue(language) {
                CommandPaletteIndex.cache = nil
                let items = CommandPaletteIndex.items(for: catalog.entries)
                for item in items.prefix(120) {
                    let row = PaletteRow(item: item.entry, state: FlayerCommandState(), isSelected: false, action: {})
                    let height = host(row, width: 600).fittingSize.height
                    #expect(height == FlayerMetrics.paletteRowHeightSingleLine, "\(language.rawValue) \(item.entry.titleZH): \(height)")
                }
                CommandPaletteIndex.cache = nil
            }
        }
    }

    // MARK: D9 - a utility panel opens as tall as its content, title bar included

    @Test func aPanelsHeightIncludesTheBandOfItsTitleBar() {
        #expect(FlayerUtilityWindows.titleBarHeight >= 20 && FlayerUtilityWindows.titleBarHeight <= 60, "\(FlayerUtilityWindows.titleBarHeight)")
        func page() -> some View { UtilityPanelPage(title: "KI-Transkription", status: "Kein verwendbares whisper.cpp-Programm gefunden.") { Section("Engine") { Text("Modell") } } }
        let alone = host(page().flayerTextScaleRoot().flayerHostedRoot(), width: 560).fittingSize.height
        #expect(FlayerUtilityWindows.fittingHeight(of: page(), width: 560) == ceil(alone + FlayerUtilityWindows.titleBarHeight))
    }

    @Test func theStatusBoxAndTheLastRowSitInsideTheWindowTheyOpenAtWithAMargin() throws {
        // The real window: transparent title bar over full-size content, at the size the rule gives; the lowest thing drawn keeps
        // a margin to the bottom edge (the box and Cancel were cut by it before).
        func page(_ status: String) -> some View {
            UtilityPanelPage(title: "KI-Transkription", status: status) {
                Section("Erkennungs-Engine") { Text("Engine"); Text("Modell"); Text("Sprache") }
                Section("Aktuelle Medien") { Text("Datei"); HStack { Spacer(); SettingsButton("Abbrechen") {} } }
            }
            .tint(FlayerPalette.accent)
        }
        let status = "Kein verwendbares whisper.cpp-Programm oder -Modell gefunden. Modelldatei prüfen und noch ein paar Worte mehr, damit der Text umbricht."
        let designed = NSSize(width: 560, height: 300)
        let opening = FlayerUtilityWindows.openingSize(designed: designed, contentHeight: FlayerUtilityWindows.fittingHeight(of: page(status), width: 560), screenHeight: 2000)
        #expect(opening.height > designed.height)
        let hosting = NSHostingView(rootView: page(status).flayerTextScaleRoot().flayerHostedRoot())
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: opening), styleMask: FlayerUtilityWindows.windowStyle, backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: opening)
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let reference = try #require(rep.colorAt(x: 1, y: rep.pixelsHigh - 2))
        let scale = CGFloat(rep.pixelsHigh) / opening.height
        var lowest = -1
        rows: for y in stride(from: rep.pixelsHigh - 1, through: 0, by: -1) {
            for x in stride(from: 8, to: rep.pixelsWide - 8, by: 2) {
                guard let c = rep.colorAt(x: x, y: y) else { continue }
                if abs(c.redComponent - reference.redComponent) + abs(c.greenComponent - reference.greenComponent) + abs(c.blueComponent - reference.blueComponent) > 0.02 { lowest = y; break rows }
            }
        }
        #expect(lowest > 0)
        let margin = (CGFloat(rep.pixelsHigh) - CGFloat(lowest)) / scale
        #expect(margin >= 12, "the status box ends \(margin) pt above the bottom edge")
    }

    // MARK: D20

    @Test func theJapaneseFrameExportSentenceUsesTheIdeographicComma() {
        FlayerL10n.$override.withValue(.ja) {
            let text = FL("，并生成一张缩略图拼图。")
            #expect(!text.hasPrefix(", ") && text.hasPrefix("、"), "\(text)")
        }
    }
}
