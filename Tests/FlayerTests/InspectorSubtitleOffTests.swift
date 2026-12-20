import Testing
@testable import Flayer

@MainActor
struct InspectorSubtitleOffTests {
    @Test func primaryOffUsesTheMenuCommand() throws {
        var sent: [FlayerCommandID] = []
        SubtitleTab.turnOffPrimary { sent.append($0) }
        #expect(sent == [SubtitleCommands.off])
        #expect(sent.map(\.rawValue) == ["flayer.subtitle.off"])
        let catalog = try CommandCatalog()
        #expect(catalog.record(for: SubtitleCommands.off)?.action?.name == "subtitleOff")
    }
}
