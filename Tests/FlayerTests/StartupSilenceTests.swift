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

    @Test func rememberedVolumeIsVisibleAndSurvivesSavingWithoutPlayback() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (c, session, store, file) = try rememberedVolumeContext(in: folder, volume: 0.5)
        #expect(c.mpv == nil)
        #expect(session.model.volume == 0.5)

        store.captureRuntimeState()
        #expect(store.value.lastVolume == 0.5)
        let saved = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file))
        #expect(saved.lastVolume == 0.5)
        await c.shutdown(); c.library.close()
    }

    @Test(arguments: FlayerEngineKind.allCases, [0.5, 1.5])
    func firstPlaybackUsesRememberedVolume(_ engine: FlayerEngineKind, _ remembered: Double) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tone = folder.appendingPathComponent("tone.wav")
        try writeTone(to: tone)
        let (c, session, store, _) = try rememberedVolumeContext(in: folder, volume: remembered)
        let muted = remembered > 1
        if muted { c.setMuted(true) }
        do {
            try await c.open(.init(source: .url(tone), autoplay: false, enginePreference: engine))
            let expected = engine == .mpv ? remembered : min(remembered, 1)
            #expect(session.model.engine == engine)
            #expect(session.model.volume == expected)
            #expect(session.model.isMuted == muted)
            if engine == .mpv {
                let core = try #require(c.mpv)
                #expect(try await core.propertyDouble("volume") == expected * 100)
                #expect(try await core.propertyFlag("mute") == muted)
            } else {
                #expect(c.avEngine.volume == Float(expected))
                #expect(c.avEngine.player.volume == (muted ? 0 : Float(expected)))
            }
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
        withExtendedLifetime(store) {}
    }

    private func rememberedVolumeContext(in folder: URL, volume: Double) throws
        -> (PlaybackCoordinator, FlayerSession, FlayerPreferencesStore, URL) {
        let file = folder.appendingPathComponent("preferences.json")
        try Data(#"{"lastVolume":\#(volume),"rememberVolume":true,"persistHistory":false}"#.utf8).write(to: file)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false,
                                                         persistHistory: false, playbackRangeStorageURL: nil),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        // Volume uses the coordinator directly. Leave the audio-device monitor idle for these tests.
        c.commandRuntime?.mediaService = nil
        let session = FlayerSession(controller: c)
        let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        store.attach(to: session)
        return (c, session, store, file)
    }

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
        #expect(osd.symbol == FlayerVolumeGlyph.symbol(volume: 1, isMuted: false) && osd.level != nil)
        await c.shutdown(); c.library.close()
    }
}
