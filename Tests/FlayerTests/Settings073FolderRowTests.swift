import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// 0.8.0 ui-settings, return 2 (W1): the folder rows (保存位置, 下载文件夹) stay inside their card in a narrow settings window.
@Suite("Settings073 folder rows in a narrow window", .serialized)
@MainActor struct Settings073FolderRowTests {
    private final class Frames { var all: [String: CGRect] = [:] }

    private func settle(_ host: NSView) {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    /// The probes of a view mounted at a pane width, in a host that is never ordered on screen.
    private func probes<V: View>(_ view: V, width: CGFloat) -> [String: CGRect] {
        _ = NSApplication.shared
        let frames = Frames()
        let root = view.frame(width: width, height: 700, alignment: .top)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { name, frame in frames.all[name] = frame }
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerHoverOverride, false)
            .environment(\.colorScheme, .light)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host)
        return frames.all
    }

    /// The widths of the page: the least it gets in the language, and that of the window as it opens.
    private var paneWidths: [CGFloat] { SettingsPaneTestWidths.pages }

    private let longPath = "~/Movies/Archive/2026/ProjectRecordings/Subfolder/AudioCaptureOutput"
    private let longDownloadFolder = "/Volumes/Archive/2026/ProjectRecordings/Subfolder/FinishedDownloads"

    private func captureFrames(width: CGFloat, canReset: Bool, path: String? = nil) -> [String: CGRect] {
        probes(Form {
            Section {
                FlayerSettingsActionRow(title: "A") { SettingsButton("One") {} }
                FlayerSettingsActionRow(title: "B") { SettingsButton("Two") {} }
            }
            Section {
                FlayerSettingsActionRow(title: "C") { SettingsButton("Three") {} }
                CaptureLocationRow(path: path ?? longPath, canReset: canReset, choose: {}, open: {}, reset: {})
                FlayerSettingsActionRow(title: "D") { SettingsButton("Four") {} }
            }
        }.settingsPageForm(width: width), width: width)
    }

    /// The edges of a card's content at a pane width, read from a form without a folder row: a row that sticks out widens its
    /// whole form, so the rows beside it say nothing about where the card should end.
    private func card(width: CGFloat) throws -> CGRect {
        let frames = probes(Form { Section { FlayerSettingsActionRow(title: "A") { SettingsButton("One") {} } } }.settingsPageForm(width: width), width: width)
        return try #require(frames["settings.actionRow.A"])
    }

    private func handoffFrames(width: CGFloat, folderPath: String?) throws -> [String: CGRect] {
        let folder = try ArtworkTestSupport.scratchFolder("settings073-folder-row")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        store.attach(to: session)
        return FlayerPreferencesStore.$scopedStore.withValue(store) {
            store.value.handoffLocalWatchFolder = folderPath
            return probes(Form {
                Section { FlayerSettingsActionRow(title: "A") { SettingsButton("One") {} } }
                HandoffSettingsSection(session: session)
            }.settingsPageForm(width: width)
                .environment(\.handoffSettingsInputs, HandoffSettingsInputs(applications: [], cloudApplicationName: nil, automaticPrefersCloud: false)),
                          width: width)
        }
    }

    private func naturalWidth<V: View>(_ view: V) -> CGFloat { NSHostingView(rootView: view.fixedSize()).fittingSize.width }

    /// Label, path and buttons lie inside the card, none of them on another, the buttons whole. One line when label, buttons, gaps
    /// and `min(natural, 96)` of the path fit; otherwise label and path on one line and the buttons under them at the trailing edge.
    private func expectForm(_ frames: [String: CGRect], card: CGRect, label: String, path: String, pathNatural: CGFloat,
                            buttons: [String], titles: [String], _ note: String) throws {
        let row = try #require(frames[label + ".row"], "\(note): no folder row")
        let name = try #require(frames[label], "\(note): no label")
        let shown = try #require(frames[path], "\(note): no path")
        let pills = try buttons.map { try #require(frames[$0], "\(note): no \($0)") }
        let parts = [(label, name), (path, shown)] + Array(zip(buttons, pills))
        let dump = "card \(card.minX)...\(card.maxX), row \(row), " + parts.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        #expect(abs(row.minX - card.minX) <= 0.5 && abs(row.maxX - card.maxX) <= 0.5, "\(note): the row is not as wide as its card; \(dump)")
        for (part, frame) in parts {
            #expect(frame.minX >= card.minX - 0.5 && frame.maxX <= card.maxX + 0.5 && frame.minY >= row.minY - 0.5 && frame.maxY <= row.maxY + 0.5,
                    "\(note): \(part) is outside the row; \(dump)")
        }
        for (index, first) in parts.enumerated() {
            for second in parts[(index + 1)...] {
                let shared = first.1.intersection(second.1)
                #expect(shared.isNull || shared.width <= 0.5 || shared.height <= 0.5, "\(note): \(first.0) and \(second.0) overlap; \(dump)")
            }
        }
        for (pill, title) in zip(pills, titles) {
            #expect(pill.width >= naturalWidth(SettingsButton(title) {}) - 0.5, "\(note): \(title) is squeezed; \(dump)")
        }
        let least = min(pathNatural, FlayerMetrics.settingsFolderPathMinWidth)
        // The room beside the label and, when they stand on its line, the buttons. The path itself is cut at a letter: it may be one shorter.
        let first = try #require(pills.first, "\(note)")
        let room = (abs(first.midY - shown.midY) <= 0.5 ? first.minX - FlayerSpace.sm : card.maxX) - name.maxX - FlayerSpace.sm
        #expect(room >= least - 0.5 && shown.width >= least - 8, "\(note): the path has \(shown.width) of \(room), needs \(least); \(dump)")
        #expect(abs(name.minX - card.minX) <= 0.5 && abs(shown.midY - name.midY) <= 0.5, "\(note): label and path are not one line; \(dump)")
        for (first, second) in zip(pills, pills.dropFirst()) {
            #expect(second.minY > first.maxY - 0.5 || (abs(second.midY - first.midY) <= 0.5 && second.minX >= first.maxX + FlayerSpace.sm - 0.5),
                    "\(note): the buttons are out of order; \(dump)")
        }
        let buttonsWidth = pills.reduce(0) { $0 + $1.width } + FlayerSpace.sm * CGFloat(pills.count - 1)
        let needed = name.width + FlayerSpace.sm + least + FlayerSpace.sm + buttonsWidth
        let oneLine = abs(pills[0].midY - name.midY) <= 0.5
        if needed <= card.width - 1 { #expect(oneLine, "\(note): \(needed) fits \(card.width) but takes two lines; \(dump)") }
        if needed > card.width + 1 { #expect(!oneLine, "\(note): \(needed) does not fit \(card.width) on one line; \(dump)") }
        if oneLine {
            #expect(pills.allSatisfy { abs($0.midY - name.midY) <= 0.5 } && abs(pills[pills.count - 1].maxX - card.maxX) <= 0.5, "\(note): \(dump)")
        } else {
            #expect(abs(shown.maxX - card.maxX) <= 0.5, "\(note): the path does not end at the edge; \(dump)")
            #expect(abs(pills[0].minY - max(name.maxY, shown.maxY) - FlayerSpace.xs) <= 0.5, "\(note): the space between the lines; \(dump)")
            for line in Dictionary(grouping: pills, by: { $0.minY.rounded() }).values {
                #expect(abs((line.map(\.maxX).max() ?? 0) - card.maxX) <= 0.5, "\(note): a line of buttons does not end at the edge; \(dump)")
            }
            #expect((pills.count == 1) || buttonsWidth > card.width || pills.allSatisfy { abs($0.midY - pills[0].midY) <= 0.5 },
                    "\(note): the buttons fit one line but take more; \(dump)")
        }
    }

    private let captureButtons = ["capture.choose", "capture.open", "capture.reset"]
    private var captureTitles: [String] { [FL("选择…"), FL("打开"), FL("恢复默认")] }

    private func expectCapture(_ frames: [String: CGRect], card: CGRect, canReset: Bool, _ note: String) throws {
        let count = canReset ? 3 : 2
        try expectForm(frames, card: card, label: "capture.label", path: "capture.path", pathNatural: naturalWidth(Text(verbatim: longPath).lineLimit(1)),
                       buttons: Array(captureButtons.prefix(count)), titles: Array(captureTitles.prefix(count)), note)
    }

    @Test func theSaveLocationRowStaysInsideItsCardInEveryLanguage() throws {
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                for pane in paneWidths {
                    let card = try card(width: pane)
                    for canReset in [false, true] {
                        try expectCapture(captureFrames(width: pane, canReset: canReset), card: card, canReset: canReset,
                                          "\(language.rawValue) pane \(pane) reset \(canReset)")
                    }
                }
            }
        }
    }

    @Test func theDownloadFolderRowStaysInsideItsCardInEveryLanguage() throws {
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                for pane in paneWidths {
                    let card = try card(width: pane)
                    for folder in [longDownloadFolder, nil] {
                        let shown = folder ?? FL("未选择")
                        try expectForm(handoffFrames(width: pane, folderPath: folder), card: card, label: "handoff.folder.label",
                                       path: "handoff.folder.path",
                                       pathNatural: naturalWidth(Text(verbatim: shown).flayerFont(.cardCaption).lineLimit(1)),
                                       buttons: ["handoff.folder.choose", "handoff.folder.clear"], titles: [FL("选择…"), FL("清除", context: "folder")],
                                       "\(language.rawValue) pane \(pane) folder \(folder != nil)")
                    }
                }
            }
        }
    }

    @Test func chineseKeepsOneLineFrenchStacksAndGermanButtonsContinueOnAFurtherLine() throws {
        try FlayerL10n.$override.withValue(.zhHans) {
            let frames = captureFrames(width: SettingsPaneTestWidths.page(window: 1180), canReset: true)
            let label = try #require(frames["capture.label"])
            for name in ["capture.path"] + captureButtons {
                #expect(abs(try #require(frames[name]).midY - label.midY) <= 0.5, "zh-Hans: \(name) is not on the label's line")
            }
        }
        try FlayerL10n.$override.withValue(.fr) {
            let frames = captureFrames(width: SettingsPaneTestWidths.narrowestPage(), canReset: true)
            let label = try #require(frames["capture.label"])
            #expect(abs(try #require(frames["capture.path"]).midY - label.midY) <= 0.5, "fr: the path leaves the label's line")
            for name in captureButtons { #expect(try #require(frames[name]).minY >= label.maxY, "fr: \(name) is not below the label") }
        }
        try FlayerL10n.$override.withValue(.de) {
            // On the page the three fit one line even at its least width; the rule for less room still holds.
            let frames = captureFrames(width: 380, canReset: true)
            let open = try #require(frames["capture.open"]), reset = try #require(frames["capture.reset"])
            #expect(reset.minY >= open.maxY, "de: the three buttons do not fit one line: \(open), \(reset)")
        }
    }

    @Test func theRowOfTwoAndOfMoreLinesKeepsTheSpaceOfTheSharedRows() throws {
        for language in [FlayerL10n.Language.fr, .de] {
            try FlayerL10n.$override.withValue(language) {
                let frames = captureFrames(width: SettingsPaneTestWidths.narrowestPage(), canReset: true)
                let a = try #require(frames["settings.actionRow.A"]), b = try #require(frames["settings.actionRow.B"])
                let c = try #require(frames["settings.actionRow.C"]), d = try #require(frames["settings.actionRow.D"])
                let row = try #require(frames["capture.label.row"])
                let shared = b.minY - a.maxY
                #expect(row.height > c.height + 10, "\(language.rawValue): this is the stacked form: \(row)")
                #expect(abs((row.minY - c.maxY) - shared) <= 0.5 && abs((d.minY - row.maxY) - shared) <= 0.5,
                        "\(language.rawValue): above \(row.minY - c.maxY), below \(d.minY - row.maxY), between shared rows \(shared)")
            }
        }
    }

    private struct OfferProbeLayout: Layout {
        let onMeasured: @Sendable ([CGSize]) -> Void

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            onMeasured([0, 250, 360, .infinity].map { subviews[0].sizeThatFits(ProposedViewSize(width: $0, height: nil)) }
                       + [subviews[0].sizeThatFits(.unspecified)])
            return subviews[0].sizeThatFits(proposal)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    @Test func theRowNeverAsksForMoreThanAFiniteOfferUnlessOneButtonOrTheLabelIsWider() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                final class Box: @unchecked Sendable { var sizes: [CGSize] = [] }
                let box = Box()
                _ = probes(OfferProbeLayout(onMeasured: { box.sizes = $0 }) {
                    CaptureLocationRow(path: longPath, canReset: true, choose: {}, open: {}, reset: {})
                }, width: 520)
                let widest = (captureTitles.map { naturalWidth(SettingsButton($0) {}) }
                              + [naturalWidth(Text(verbatim: FL("保存位置")))]).max() ?? 0
                #expect(box.sizes.count == 5)
                for (offer, size) in zip([0, 250, 360] as [CGFloat], box.sizes) {
                    #expect(size.width <= max(offer, widest) + 0.5, "\(language.rawValue): \(size) for an offer of \(offer), widest part \(widest)")
                }
                #expect(box.sizes.allSatisfy { $0.width.isFinite && $0.height.isFinite && $0.height > 0 }, "\(language.rawValue): \(box.sizes)")
            }
        }
    }
}
