import AppKit
import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite(.serialized)
struct PlaybackHoldCoordinatorTests {
    enum MPVHoldExit: String, CaseIterable, Sendable {
        case release, toggle, endOfFile, newOpen, engineError
    }

    private static let savedRate = 1.25
    private static let eventMarker = "Fixture finished testing hold events"

    @Test
    func relativeSeekReturnsRefusalsAndLegacyDispatchDoesNotEmitErrors() async throws {
        try await withPlayer { coordinator, _, _ in
            coordinator.playbackClock = { 0 }
            coordinator.model.phase = .loading
            #expect(coordinator.seekRelative(5) == .loading)
            coordinator.model.phase = .playing
            coordinator.model.media = .init(title: "Fixture live", isLive: true, engine: .mpv, renderer: "Fixture")
            #expect(coordinator.seekRelative(5) == .liveWithoutSeekableWindow)
            coordinator.model.media?.isLive = false
            #expect(coordinator.seekRelative(5) == .notSeekable)

            coordinator.seek(.relative(5))
            coordinator.seek(.relative(5))
            coordinator.announceMessage(Self.eventMarker, symbol: nil)
            var refusals = 0
            for await event in coordinator.events {
                if event == .message(Self.eventMarker, symbol: nil) { break }
                if event == .message(FlayerSeekRefusal.notSeekable.message, symbol: nil) { refusals += 1 }
                if case .error(let error) = event { Issue.record("Relative seek refusal emitted an error: \(error.message)") }
            }
            #expect(refusals == 1)
        }
    }

    @Test
    func withNothingOpenARelativeSeekAsksToOpenMediaFirst() async throws {
        try await withPlayer { coordinator, _, _ in
            #expect(coordinator.seekRelative(5) == .noMedia)
            #expect(FlayerSeekRefusal.noMedia.message == FL("请先打开媒体"))
            coordinator.model.phase = .loading
            #expect(coordinator.seekRelative(5) == .loading, "an open in progress keeps its own reason")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: MPVHoldExit.allCases)
    func forwardHoldRestoresMPVRateOnEachPlaybackExit(_ exit: MPVHoldExit) async throws {
        try await withPlayer { coordinator, folder, media in
            try await coordinator.open(.init(source: .url(media), enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            try await beginForwardHold(coordinator, core: core)

            switch exit {
            case .release:
                coordinator.endHoldPlayback()
            case .toggle:
                coordinator.togglePlayPause()
                try await waitForModel { coordinator.model.phase == .paused }
                #expect(try await core.propertyFlag("pause") == true)
            case .endOfFile:
                let duration = try #require(coordinator.model.duration)
                // Seek on the core to produce a real EOF without triggering the coordinator's ordinary seek cleanup.
                try await core.seek(to: duration - 0.125)
                try await waitForModel { coordinator.model.phase == .ended }
            case .newOpen:
                let replacement = folder.appendingPathComponent("04 Replacement.wav")
                try FileManager.default.copyItem(at: media, to: replacement)
                try await coordinator.open(.init(source: .url(replacement), autoplay: false, enginePreference: .mpv))
                #expect(coordinator.model.media?.sourceURL == replacement)
            case .engineError:
                // Deliver the phase used by both engine observers. The preceding rate change and restoration use real libmpv.
                coordinator.updateHoldPlayback(for: .failed(.init(category: .decoderFailure, message: "Fixture decoder failure")))
            }

            await coordinator.waitForHoldPlaybackToFinish()
            #expect(coordinator.holdPlayback.direction == nil)
            #expect(try await core.propertyDouble("speed") == Self.savedRate)
            #expect(coordinator.model.rate == Self.savedRate)
            try await expectNoRateEvents(from: coordinator)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func qualitySwitchRestoresRateAndRefusesAnotherHoldWhileReplacingTheStream() async throws {
        try await withPlayer { coordinator, folder, media in
            let alternate = folder.appendingPathComponent("04 Alternate.wav")
            try FileManager.default.copyItem(at: media, to: alternate)
            let host = "videos-hold.example.com"
            let adapter = QualityFixtureAdapter(host: host) {
                [LiveStreamCandidate(id: "high", variantID: "high", label: "720p", url: media,
                                     transport: .http, container: "wav", lineID: "local", height: 720),
                 LiveStreamCandidate(id: "low", variantID: "low", label: "360p", url: alternate,
                                     transport: .http, container: "wav", lineID: "local", height: 360)]
            }
            coordinator.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]),
                session: .init(store: LiveSessionStore()), capabilities: .init())
            coordinator.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
            let page = try #require(URL(string: "https://\(host)/watch/1"))
            try await coordinator.open(.init(source: .url(page), enginePreference: .mpv))
            #expect(coordinator.webQuality.playingEntryID == "720p")
            let core = try #require(coordinator.mpv)
            try await beginForwardHold(coordinator, core: core)
            var switchObserved = false
            coordinator.webQualityWillRestore = {
                switchObserved = true
                #expect(coordinator.webQuality.isSwitching)
                #expect(coordinator.holdPlayback.direction == nil)
                #expect(coordinator.beginHoldPlayback(.forward) == .refused(.qualitySwitch))
                #expect(coordinator.beginHoldPlayback(.backward) == .refused(.qualitySwitch))
            }
            defer { coordinator.webQualityWillRestore = nil }

            try await coordinator.selectWebQuality("360p")

            #expect(switchObserved)
            #expect(coordinator.webQuality.playingEntryID == "360p")
            #expect(try await core.propertyString("path") == alternate.path)
            #expect(try await core.propertyDouble("speed") == Self.savedRate)
            try await expectNoRateEvents(from: coordinator)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func avFoundationForwardHoldLeavesTheEnginePreferenceAtItsPreviousRate() async throws {
        try await withPlayer { coordinator, _, media in
            let av = coordinator.avEngine
            av.setRate(Float(Self.savedRate))
            try await coordinator.open(.init(source: .url(media), enginePreference: .avfoundation))
            try await waitForModel { coordinator.model.phase == .playing }
            #expect(coordinator.model.rate == Self.savedRate)

            try #require(coordinator.beginHoldPlayback(.forward) == .started(rate: 2))
            #expect(coordinator.holdPlayback.direction == .forward)
            #expect(av.player.rate == 2)
            #expect(Double(av.rate) == Self.savedRate)
            #expect(coordinator.model.rate == Self.savedRate)
            coordinator.endHoldPlayback()
            await coordinator.waitForHoldPlaybackToFinish()

            #expect(coordinator.holdPlayback.direction == nil)
            #expect(Double(av.player.rate) == Self.savedRate)
            #expect(Double(av.rate) == Self.savedRate)
            try await expectNoRateEvents(from: coordinator)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func mpvRewindPausesTheCoreAndResumesThePreviousPlaybackRateOnRelease() async throws {
        try await withPlayer { coordinator, _, media in
            try await coordinator.open(.init(source: .url(media), startTime: 60, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            try await setSavedRate(coordinator, core: core)
            let events = await core.events()

            try #require(coordinator.beginHoldPlayback(.backward) == .started(rate: 2))
            let pauseEvent = await events.first { event in
                if case .propertyChanged("pause", .flag(true)) = event { return true }
                return false
            }
            try #require(pauseEvent != nil)
            #expect(try await core.propertyFlag("pause") == true)
            #expect((await core.playbackSnapshot()).rate == Self.savedRate)
            #expect(coordinator.holdPlayback.direction == .backward)
            coordinator.endHoldPlayback()
            await coordinator.waitForHoldPlaybackToFinish()

            #expect(coordinator.holdPlayback.direction == nil)
            #expect(try await core.propertyFlag("pause") == false)
            #expect(try await core.propertyDouble("speed") == Self.savedRate)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func beginningTwiceIsRefusedAndEndingWithoutABeginChangesNothing() async throws {
        try await withPlayer { coordinator, _, media in
            try await coordinator.open(.init(source: .url(media), enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            try await setSavedRate(coordinator, core: core)
            coordinator.endHoldPlayback()
            await coordinator.waitForHoldPlaybackToFinish()
            #expect(coordinator.holdPlayback.direction == nil)
            #expect(try await core.propertyDouble("speed") == Self.savedRate)

            try #require(coordinator.beginHoldPlayback(.forward) == .started(rate: 2))
            #expect(coordinator.beginHoldPlayback(.forward) == .refused(.alreadyHolding))
            #expect(coordinator.beginHoldPlayback(.backward) == .refused(.alreadyHolding))
            #expect(coordinator.holdPlayback.direction == .forward, "the refused begins leave the running hold alone")
            coordinator.endHoldPlayback()
            coordinator.endHoldPlayback()
            await coordinator.waitForHoldPlaybackToFinish()
            #expect(coordinator.holdPlayback.direction == nil)
            #expect(try await core.propertyDouble("speed") == Self.savedRate)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [FlayerEngineKind.mpv, .avfoundation])
    func anOpenWithoutAutoplayStaysPausedUntilAToggle(_ engine: FlayerEngineKind) async throws {
        try await withPlayer { coordinator, _, media in
            try await coordinator.open(.init(source: .url(media), autoplay: false, enginePreference: engine))
            try await waitForModel { coordinator.model.phase == .paused }
            #expect(!coordinator.wantsPauseControl)
            if engine == .mpv {
                let core = try #require(coordinator.mpv)
                #expect(try await core.propertyFlag("pause") == true)
            } else {
                #expect(coordinator.avEngine.player.rate == 0)
            }
            #expect(coordinator.beginHoldPlayback(.forward) == .refused(.notPlaying))
            coordinator.togglePlayPause()
            try await waitForModel { coordinator.model.phase == .playing }
        }
    }

    /// The rewind loop reads the injected clock: its target is the start minus twice the elapsed time, never below zero,
    /// and reaching the beginning ends the hold on its own.
    @Test(.timeLimit(.minutes(1)))
    func theRewindLoopFollowsTheInjectedClockAndStopsAtTheBeginning() async throws {
        try await withPlayer { coordinator, _, media in
            try await coordinator.open(.init(source: .url(media), startTime: 60, enginePreference: .mpv))
            var now = 1_000.0
            coordinator.playbackClock = { now }
            let start = coordinator.model.position
            try #require(start > 50)
            try #require(coordinator.beginHoldPlayback(.backward) == .started(rate: 2))

            now += 5
            try await waitForModel { coordinator.model.position <= start - 9 }
            #expect(coordinator.holdPlayback.direction == .backward)

            now += 1_000
            try await waitForModel { coordinator.holdPlayback.direction == nil }
            await coordinator.waitForHoldPlaybackToFinish()
            #expect(coordinator.model.position < 1, "the target clamps at the beginning")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aLaterOpeningReloadOfTheSameFileCannotResumeAPausedPlayer() async throws {
        try await withPlayer { coordinator, _, media in
            try await coordinator.open(.init(source: .url(media), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            // The coordinator forgets the open's intent when the open ends: the backend must have dropped it too, so a
            // stale "play" cannot be re-applied by a later file-loaded event. An intent the backend never held is ignored.
            let stale = PlaybackOpenIntent(autoplay: true)
            try await core.applyOpeningPlaybackIntent(stale)
            #expect(try await core.propertyFlag("pause") == true)
            let held = PlaybackOpenIntent(autoplay: false)
            _ = try await core.load(url: media, headers: [:], autoplay: false, openingPlaybackIntent: held)
            try await core.waitUntilReady()
            held.update(true)
            await core.finishOpeningPlaybackIntent(held)
            try await core.applyOpeningPlaybackIntent(held)
            #expect(try await core.propertyFlag("pause") == true, "a finished open's intent is no longer applied")
        }
    }

    /// End to end: the coordinator's own open() ends with the backend dropping the open's intent, so a later file-loaded
    /// event cannot re-apply it (nothing here calls finishOpeningPlaybackIntent by hand).
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func afterOpenCompletesTheBackendHoldsNoOpeningIntent(_ autoplay: Bool) async throws {
        try await withPlayer { coordinator, folder, media in
            try await coordinator.open(.init(source: .url(media), autoplay: autoplay, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            #expect(await core.holdsOpeningPlaybackIntent == false, "autoplay \(autoplay)")
            // A second open replaces the first and ends the same way.
            let replacement = folder.appendingPathComponent("05 Second.wav")
            try FileManager.default.copyItem(at: media, to: replacement)
            try await coordinator.open(.init(source: .url(replacement), autoplay: !autoplay, enginePreference: .mpv))
            #expect(await core.holdsOpeningPlaybackIntent == false)
        }
    }

    /// A rewind tick that outlives its hold must not move a newer open or a newer hold: the loop checks its generation
    /// before it seeks. The clock jumps far ahead after the hold ended, the newer open must stay where it started.
    @Test(.timeLimit(.minutes(1)))
    func aStaleRewindTickNeverMovesANewerOpenOrHold() async throws {
        try await withPlayer { coordinator, folder, media in
            try await coordinator.open(.init(source: .url(media), startTime: 60, enginePreference: .mpv))
            var now = 1_000.0
            coordinator.playbackClock = { now }
            try #require(coordinator.beginHoldPlayback(.backward) == .started(rate: 2))

            let replacement = folder.appendingPathComponent("06 Newer.wav")
            try FileManager.default.copyItem(at: media, to: replacement)
            try await coordinator.open(.init(source: .url(replacement), autoplay: false, startTime: 30, enginePreference: .mpv))
            await coordinator.waitForHoldPlaybackToFinish()
            #expect(coordinator.holdPlayback.direction == nil)
            let start = coordinator.model.position
            try #require(start > 25 && start < 35)
            now += 1_000   // a stale tick would now rewind to the beginning
            await coordinator.waitForHoldPlaybackToFinish()
            #expect(coordinator.model.media?.sourceURL == replacement)
            #expect(abs(coordinator.model.position - start) < 1, "the newer open stayed where it started")

            // A newer hold starts from its own position; the finished one's planner does not leak into it.
            coordinator.play()
            try await waitForModel { coordinator.model.phase == .playing }
            let second = coordinator.model.position
            try #require(coordinator.beginHoldPlayback(.backward) == .started(rate: 2))
            now += 3
            try await waitForModel { coordinator.model.position <= second - 4 }
            #expect(coordinator.model.position > 20, "the second hold rewinds from its own start, not from the first one's")
            coordinator.endHoldPlayback()
            await coordinator.waitForHoldPlaybackToFinish()
        }
    }

    private func withPlayer(_ verify: @MainActor (PlaybackCoordinator, URL, URL) async throws -> Void) async throws {
        let folder = try AudioTestSupport.makeFolder("hold-playback")
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent("01 Fixture.wav")
        // The long, silent timeline leaves EOF entirely under test control. Generate it in memory without a subprocess.
        let sampleRate = 16_000
        let pcm = [UInt8](repeating: 0, count: 120 * sampleRate * 2)
        try Data(SurroundFixtures.wav(channels: 1, rate: sampleRate, data: pcm)).write(to: media)

        _ = NSApplication.shared
        var configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, persistHistory: false)
        configuration.similarFiles = .selected
        let defaults = TemporaryDefaults.make()
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("02 Playlist.json"), defaults: defaults),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("03 Library.sqlite")), commandDefaults: defaults)
        coordinator.avEngine.muted = true
        defer { coordinator.library.close() }
        do {
            try await verify(coordinator, folder, media)
        } catch {
            await coordinator.shutdown()
            throw error
        }
        await coordinator.shutdown()
    }

    private func beginForwardHold(_ coordinator: PlaybackCoordinator, core: MPVBackend) async throws {
        try await setSavedRate(coordinator, core: core)
        try #require(coordinator.beginHoldPlayback(.forward) == .started(rate: 2))
        await coordinator.waitForForwardHoldActivation()
        #expect(coordinator.holdPlayback.direction == .forward)
        #expect(try await core.propertyDouble("speed") == 2)
        #expect(coordinator.model.rate == Self.savedRate)
    }

    private func setSavedRate(_ coordinator: PlaybackCoordinator, core: MPVBackend) async throws {
        try await core.setRate(Self.savedRate)
        try await waitForModel { coordinator.model.rate == Self.savedRate }
    }

    private func waitForModel(_ condition: @escaping @MainActor () -> Bool) async throws {
        while !condition() {
            try Task.checkCancellation()
            await FlayerObservation.nextChange { _ = condition() }
        }
    }

    private func expectNoRateEvents(from coordinator: PlaybackCoordinator) async throws {
        coordinator.announceMessage(Self.eventMarker, symbol: nil)
        for await event in coordinator.events {
            if event == .message(Self.eventMarker, symbol: nil) { return }
            if case .rateChanged(let rate) = event { Issue.record("Hold emitted normal rate change to \(rate)") }
        }
        throw CancellationError()
    }
}
