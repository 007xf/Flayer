import Foundation
import Testing
@testable import Flayer

@Suite("The backend's one receiver of events")
struct VodPlaybackOnEventOwnershipTests {
    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer")

    private static func swiftFiles() -> [URL] {
        let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        return (walker?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
    }

    @Test func onlyTheSessionAssignsOnEvent() throws {
        var found: [String] = []
        for file in Self.swiftFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) where line.contains("onEvent =") {
                found.append(file.lastPathComponent)
            }
        }
        #expect(found == ["FlayerSession.swift"], "found: \(found)")
    }

    @Test func theSessionWiresItToTheDispatcher() throws {
        let session = try String(contentsOf: Self.sources.appendingPathComponent("Flayer/Model/FlayerSession.swift"), encoding: .utf8)
        #expect(session.contains("p.onEvent = { [weak self] in self?.handleVodPlayerEvent($0) }"))
    }

    @MainActor @Test func vodPlaybackEventsReachTheSessionsUIStateAtRuntime() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodevent-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: library
        )
        let session = FlayerSession(controller: controller)
        let callback = try #require(session.vodPlayback.onEvent)
        callback(.editedPlaylist(skippedSegments: 3))
        #expect(session.ui.vodPlayback.adStatus == .skipped(3))
        callback(.hlsNotApplied(reason: .unchanged))
        #expect(session.ui.vodPlayback.adStatus == .notApplied(.unchanged))
    }
}
