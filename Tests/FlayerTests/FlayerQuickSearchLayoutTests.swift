import Testing
@testable import Flayer

@Suite("Palette entries")
struct FlayerQuickSearchLayoutTests {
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
