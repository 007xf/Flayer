import Foundation
import Testing
@testable import Flayer

@Suite("Playback control and intent during open", .serialized)
@MainActor struct PlaybackOpenIntentTests {
    @Test func sessionAndToggleUseTheSameDecisionForEveryPhase() async throws {
        try await withCoordinator { controller, session, _ in
            let phases: [(FlayerPhase, Bool, Bool)] = [
                (.idle, false, false),
                (.loading, false, true),
                (.playing, true, true),
                (.paused, false, false),
                (.buffering(progress: nil), true, true),
                (.buffering(progress: 0.5), true, true),
                (.ended, false, false),
                (.failed(.init(category: .decoderFailure, message: "Fixture failure")), false, false)
            ] + [FlayerOpenStage.detectingPlatform, .resolvingRoom, .fetchingStreams, .selectingVariant, .probingMedia, .startingPlayback]
                .map { (.opening($0), false, true) }
            for (phase, whenPaused, whenPlaying) in phases {
                for (intent, expected) in [(false, whenPaused), (true, whenPlaying)] {
                    controller.model.phase = .idle
                    if intent { controller.play() } else { controller.pause() }
                    controller.model.phase = phase
                    #expect(phase.wantsPauseControl(userWantsPlayback: intent) == expected)
                    #expect(session.isPlaying == expected, "\(phase), wants playback: \(intent)")
                    controller.togglePlayPause()
                    #expect(controller.webQuality.playsAfterSwitch == !expected, "\(phase), wants playback: \(intent)")
                }
            }
        }
    }

    @Test(arguments: [FlayerEngineKind.mpv, .avfoundation])
    func togglingWhileThePageResolvesSetsThisOpensAutoplay(_ engine: FlayerEngineKind) async throws {
        try await withCoordinator { controller, session, folder in
            let media = try silentClip(in: folder)
            let host = "opening.example.invalid"
            let candidate = LiveStreamCandidate(id: "fixture.local", variantID: "fixture", label: "Fixture",
                                                url: media, transport: .http, lineID: "local")
            let adapter = QualityFixtureAdapter(host: host) { [candidate] }
            defer { adapter.willFetch = nil }
            controller.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]),
                                                        session: controller.liveHTTPSession, capabilities: .init())
            for restoreAutoplay in [false, true] {
                // A page of its own for each pass: a second open of the same page reuses the first resolution and would not reach the hook.
                let page = try #require(URL(string: "https://\(host)/watch/\(restoreAutoplay ? 2 : 1)"))
                adapter.willFetch = { @MainActor in
                    #expect(controller.model.phase == .opening(.resolvingRoom))
                    #expect(controller.hasOpenInFlight)
                    #expect(controller.model.media == nil)
                    #expect(session.isPlaying)
                    session.togglePlay()
                    #expect(!session.isPlaying)
                    if restoreAutoplay {
                        session.togglePlay()
                        #expect(session.isPlaying)
                    }
                }
                try await controller.open(.init(source: .url(page), autoplay: true, enginePreference: engine))
                #expect(!controller.hasOpenInFlight)
                #expect(controller.model.phase == (restoreAutoplay ? .playing : .paused))
                #expect(session.isPlaying == restoreAutoplay)
                if engine == .mpv {
                    let core = try #require(controller.mpv)
                    #expect((await core.playbackSnapshot()).state == (restoreAutoplay ? .playing : .paused))
                } else {
                    #expect(controller.avEngine.player.rate == (restoreAutoplay ? 1 : 0))
                }
            }
            #expect(adapter.fetchCount == 2)
        }
    }

    @Test(arguments: [false, true])
    func avFoundationUsesIntentChangedBeforeThePreparedItemStarts(_ restoreAutoplay: Bool) async throws {
        try await withCoordinator { controller, session, folder in
            let media = try silentClip(in: folder)
            controller.avEngine.onItemPrepared = { [weak session] _, _ in
                #expect(session?.isPlaying == true)
                session?.togglePlay()
                #expect(session?.isPlaying == false)
                if restoreAutoplay { session?.togglePlay() }
            }
            try await controller.open(.init(source: .url(media), autoplay: true, enginePreference: .avfoundation))
            #expect(controller.model.phase == (restoreAutoplay ? .playing : .paused))
            #expect(controller.avEngine.player.rate == (restoreAutoplay ? 1 : 0))
        }
    }

    private func withCoordinator(_ run: (PlaybackCoordinator, FlayerSession, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-open-intent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        controller.avEngine.muted = true
        let session = FlayerSession(controller: controller)
        do {
            try await run(controller, session, folder)
        } catch {
            await controller.shutdown()
            controller.library.close()
            throw error
        }
        await controller.shutdown()
        controller.library.close()
    }

    private func silentClip(in folder: URL) throws -> URL {
        let file = folder.appendingPathComponent("01 fixture.wav")
        let sampleRate: UInt32 = 48_000
        let byteCount = 30 * sampleRate * 2
        var wave = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ integer: T) {
            var value = integer.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        append(UInt32(36) + byteCount); wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(sampleRate)
        append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        wave.append(contentsOf: "data".utf8); append(byteCount)
        wave.append(Data(count: Int(byteCount)))
        try wave.write(to: file)
        return file
    }
}
