import Foundation
import Testing
@testable import Flayer

/// What the app applies by itself (the remembered volume at launch, the engine and the stored picture settings at
/// file open) must not raise an on-screen toast; a volume change the user makes must.
@Suite("Start-up application is silent")
@MainActor struct StartupSilenceTests {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-silent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Half a second of silence as 8 kHz mono 16-bit PCM.
    private func writeTone(to url: URL) throws {
        let samples = 4000, bytes = samples * 2
        var data = Data("RIFF".utf8)
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        func le16(_ v: Int) -> [UInt8] { (0..<2).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        data.append(contentsOf: le32(36 + bytes)); data.append(Data("WAVEfmt ".utf8))
        data.append(contentsOf: le32(16) + le16(1) + le16(1) + le32(8000) + le32(16000) + le16(2) + le16(16))
        data.append(Data("data".utf8)); data.append(contentsOf: le32(bytes)); data.append(Data(count: bytes))
        try data.write(to: url)
    }

    private func settle(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    @Test func attachingPreferencesAndOpeningAFileRaiseNoToast() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let file = folder.appendingPathComponent("preferences.json")
        try Data(#"{"lastVolume":0.5,"rememberVolume":true}"#.utf8).write(to: file)
        let store = FlayerPreferencesStore(fileURL: file)
        store.attach(to: session)
        await settle(0.4)
        #expect(session.ui.osd == nil, "the remembered volume is applied without a toast")
        let tone = folder.appendingPathComponent("tone.wav")
        try writeTone(to: tone)
        try await c.open(.init(source: .url(tone), autoplay: false))
        await settle(0.6)
        #expect(session.ui.osd == nil, "opening a file raises no toast of its own")
        await c.shutdown(); c.library.close()
        withExtendedLifetime((session, store)) {}
    }

    @Test func aVolumeChangeTheUserMakesShowsTheToast() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        #expect(session.ui.osd == nil)
        session.changeVolume(by: 0.1)
        for _ in 0..<40 where session.ui.osd == nil { await settle(0.05) }
        let osd = try #require(session.ui.osd, "a user volume change shows the volume toast")
        #expect(osd.symbol == "speaker.wave.2.fill" && osd.level != nil)
        await c.shutdown(); c.library.close()
    }
}
