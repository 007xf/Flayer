import Testing
@testable import Flayer

@Suite("Command palette search")
struct FlayerPaletteSearchTests {
    @MainActor @Test func chineseQueryFindsCommand() throws {
        let catalog = try CommandCatalog()
        CommandPaletteIndex.cache = nil
        let items = CommandPaletteIndex.items(for: catalog.entries)
        let hits = CommandPaletteIndex.search("播放信息", in: items, recent: []).map(\.entry.titleZH)
        #expect(hits.first == "播放信息")
        let empty = CommandPaletteIndex.search("", in: items, recent: ["flayer.menu.101_0_4"])
        #expect(empty.count > 5)
        #expect(!empty.dropFirst().contains { $0.entry.titleEN.lowercased().contains("close") })
    }

    /// Listed = implemented + partial. The numbers come from the catalog, so a change to the catalog data moves both sides.
    @MainActor @Test func paletteListsExactlyTheCommandsThatWorkOnMacOS() throws {
        let catalog = try CommandCatalog()
        CommandPaletteIndex.cache = nil
        let implemented = catalog.records.filter { $0.availability == "implemented" }.count
        let partial = catalog.records.filter { $0.availability == "partial" }.count
        let hidden = catalog.records.filter { $0.availability == "notApplicable" || $0.availability == "planned" }
        #expect(implemented + partial + hidden.count == catalog.entries.count)
        #expect(hidden.count > 0)

        let titled = { (entry: FlayerCommandEntry) in !FlayerCommandText.title(entry.titleZH).trimmingCharacters(in: .whitespaces).isEmpty }
        let items = CommandPaletteIndex.items(for: catalog.entries)
        #expect(items.count == catalog.entries.filter { FlayerCommandListing.isListed($0.availability) && titled($0) }.count)
        #expect(items.count <= implemented + partial)
        #expect(FlayerCommandListing.counts(catalog.entries) == (implemented + partial, hidden.count))
        #expect(items.allSatisfy { $0.entry.availability.isUsable })

        let hiddenIDs = Set(hidden.map { FlayerCommandID(rawValue: $0.id) })
        #expect(!items.contains { hiddenIDs.contains($0.id) })
        for record in hidden.prefix(40) {
            let hits = CommandPaletteIndex.search(record.titleEN, in: items, recent: [])
            #expect(!hits.contains { hiddenIDs.contains($0.id) })
        }
        // A partial command is listed and ranks like an implemented one.
        let partialRecord = try #require(catalog.records.first { $0.availability == "partial" && titled($0.entry) })
        #expect(items.contains { $0.id.rawValue == partialRecord.id })
    }

    @MainActor @Test func contextAndAllFunctionsMenusHoldOnlyListedCommands() throws {
        let catalog = try CommandCatalog()
        func leaves(_ nodes: [CommandMenuNode]) -> [FlayerCommandID] {
            nodes.flatMap { $0.children.isEmpty ? ($0.commandID.map { [$0] } ?? []) : leaves($0.children) }
        }
        func emptyGroups(_ nodes: [CommandMenuNode]) -> Int {
            nodes.reduce(0) { $0 + ($1.commandID == nil && $1.children.isEmpty ? 1 : 0) + emptyGroups($1.children) }
        }
        let tree = catalog.menuTree(resource: 101, listedOnly: true)
        let expected = catalog.records(resource: 101).filter { $0.entry.availability.isUsable }.map { FlayerCommandID(rawValue: $0.id) }
        #expect(leaves(tree) == expected)
        #expect(emptyGroups(tree) == 0)
        // The catalog data itself still reaches every classic leaf.
        #expect(leaves(catalog.menuTree(resource: 101)).count == catalog.records(resource: 101).count)
    }
}
