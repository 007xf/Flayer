import CoreGraphics
import Testing
@testable import Flayer

@Suite("Quick search layout and palette entries")
struct FlayerQuickSearchLayoutTests {
    private let scope = FlayerMetrics.quickSearchScopeWidth + 1
    private let preview = FlayerMetrics.quickSearchPreviewWidth + 1
    private let main = QuickSearchLayout.mainPreferredMinWidth

    @Test func panesDropFromTheRightAndThenTheLeftAsTheWidthShrinks() {
        func layout(_ width: CGFloat, scope wantsScope: Bool = true, preview wantsPreview: Bool = true) -> QuickSearchLayout {
            .make(availableWidth: width, availableHeight: 600, wantsScope: wantsScope, wantsPreview: wantsPreview)
        }
        // Both panes fit exactly at their combined width.
        #expect(layout(main + scope + preview).showsScope && layout(main + scope + preview).showsPreview)
        // A point less: the preview pane goes first.
        let noPreview = layout(main + scope + preview - 1)
        #expect(noPreview.showsScope && !noPreview.showsPreview)
        // The window's minimum (700 wide, 40 pt margins): the category column stays, the preview goes.
        let atMinimum = layout(700 - 2 * FlayerMetrics.overlayEdgeInset)
        #expect(atMinimum.showsScope && !atMinimum.showsPreview)
        // Narrower still: the category column goes and the results column keeps its width.
        let narrow = layout(main + scope - 1)
        #expect(!narrow.showsScope && !narrow.showsPreview && narrow.mainMinWidth == main)
        // Below the results column's own minimum it shrinks with the window.
        #expect(layout(300).mainMinWidth == 300)
        // Panes the user turned off stay off at any width.
        let off = layout(2000, scope: false, preview: false)
        #expect(!off.showsScope && !off.showsPreview)
        // Whatever the size, the visible columns fit the width.
        for width in stride(from: CGFloat(300), through: 1200, by: 7) {
            let l = layout(width)
            let used = l.mainMinWidth + (l.showsScope ? scope : 0) + (l.showsPreview ? preview : 0)
            #expect(used <= max(width, l.mainMinWidth), "width \(width)")
        }
    }

    @Test func heightFitsTheWindowWithItsMargin() {
        func height(_ available: CGFloat) -> CGFloat { QuickSearchLayout.make(availableWidth: 900, availableHeight: available, wantsScope: true, wantsPreview: true).height }
        #expect(height(1000) == FlayerMetrics.quickSearchHeight)
        #expect(height(500 - 2 * FlayerMetrics.overlayEdgeInset) == 420)
        #expect(height(100) == QuickSearchLayout.minimumHeight)
    }

    @MainActor @Test func theSameMenuEntryInTwoSubmenusIsListedOnce() throws {
        let catalog = try CommandCatalog()
        CommandPaletteIndex.cache = nil
        let plain = CommandPaletteIndex.items(for: catalog.entries)
        let collapsed = CommandPaletteIndex.items(for: catalog.entries) { catalog.actionKey(for: $0.id) }
        CommandPaletteIndex.cache = nil
        func openFile(_ items: [CommandPaletteIndex.Item]) -> [String] { items.filter { $0.entry.titleZH == "打开文件..." }.map(\.id.rawValue) }
        #expect(openFile(plain) == ["flayer.menu.101_0_0", "flayer.menu.101_0_1_0"], "both catalogue records run requestUI/openFile")
        #expect(openFile(collapsed) == ["flayer.menu.101_0_0"])
        #expect(catalog.actionKey(for: .init(rawValue: "flayer.menu.101_0_0")) == catalog.actionKey(for: .init(rawValue: "flayer.menu.101_0_1_0")))
        // Only the repeats go; nothing with a different action or without one is lost.
        let keys = collapsed.compactMap { item in catalog.actionKey(for: item.id).map { item.entry.titleZH + "|" + $0 } }
        #expect(Set(keys).count == keys.count)
        #expect(collapsed.count < plain.count)
    }
}
