import Foundation
import Testing
@testable import Flayer

@Suite("The transport bar turns the subtitles off through the command")
struct TransportSubtitleOffTests {
    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer")

    @Test func theCommandExistsInTheCatalogAsSubtitleOff() throws {
        let record = try #require(try CommandCatalog().records.first { $0.id == SubtitleCommands.off.rawValue })
        #expect(record.id == "flayer.subtitle.off")
        #expect(record.action?.name == "subtitleOff")
    }

    /// The row 关闭 at the head of the subtitle list is the one place of the player that turns them off.
    @MainActor @Test func theRowOfTheListPerformsTheCommandAndDoesNotDeselectTheTrackItself() throws {
        var performed: [FlayerCommandID] = []
        SubtitleTab.turnOffPrimary { performed.append($0) }
        #expect(performed == [SubtitleCommands.off])
        let text = try String(contentsOf: Self.sources.appendingPathComponent("Flayer/Inspector/InspectorView.swift"), encoding: .utf8)
        #expect(text.contains("Self.turnOffPrimary(using: session.perform)"))
        #expect(!text.contains("select(track: nil, kind: .subtitle"))
    }

    @MainActor @Test func subtitleOffCommandRemembersNonDefaultTrackForToggle() throws {
        let controller = CatalogFixtureController()
        let catalog = try CommandCatalog()
        let runtime = CommandCatalogRuntime(controller: controller, catalog: catalog)
        let first = FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "Default", language: "en", codec: "srt", isDefault: true, isExternal: false)
        let second = FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "Second", language: "zh", codec: "srt", isDefault: false, isExternal: false)
        controller.model.tracks = [first, second]
        controller.model.selectedTracks[.subtitle] = second.id

        // Performing SubtitleCommands.off clears the track while preserving it for a subsequent toggleSubtitles.
        runtime.perform(SubtitleCommands.off)
        #expect(controller.model.selectedTracks[.subtitle] == nil)
        let toggle = try #require(catalog.records.first { $0.action?.name == "toggleSubtitles" })
        runtime.perform(FlayerCommandID(rawValue: toggle.id))
        #expect(controller.model.selectedTracks[.subtitle] == second.id, "SubtitleCommands.off must save the previous track so toggle restores it instead of the default")
    }
}
