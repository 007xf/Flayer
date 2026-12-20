import AVFoundation
import Foundation
import Testing
@testable import Flayer

/// The session, preferences, watcher, routing and generation callbacks are the shipped ones.
/// Only transport is local: a synthetic WAV or the coordinator's existing engine boundary.
@Suite("Playback hand-offs and AV transport", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct OptBE3PlaybackTests {
    private struct LocalDrive: RemoteDriveResolving {
        let file: URL
        func owns(_ url: URL) -> Bool { url.scheme == VodURLCodec.scheme }
        func driveID(of url: URL) -> String? { owns(url) ? VodIdentity.driveID : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { MediaSource(url: file) }
    }

    private func withPlayer(_ check: @MainActor (FlayerSession, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: folder)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
                prefs.value.vodEnabled = true
                prefs.value.autoplay = false
                prefs.value.vodSources = [try VodSource(address: "https://fixture.invalid")]
                try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                    let file = folder.appendingPathComponent("时轨之门.wav")
                    let pcm = [UInt8](repeating: 0, count: 30 * 16_000 * 2)
                    try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: pcm)).write(to: file)
                    let drive = LocalDrive(file: file)
                    let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: drive)
                    defer { library.close() }
                    let playlist = PlaylistStore(fileURL: folder.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
                    var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
                                                                  audioEnabled: false, persistHistory: false, playbackRangeStorageURL: nil)
                    config.displayCapabilityOverride = .sdr
                    config.similarFiles = .selected
                    config.autoReuseTranscripts = false
                    let c = PlaybackCoordinator(configuration: config, playlist: playlist, library: library, installsCommandRuntime: true)
                    c.drives = drive
                    c.avEngine.muted = true
                    let session = FlayerSession(controller: c)
                    session.attachedPreferences = prefs
                    defer { c.scriptedEngineOpen = nil }
                    do { try await check(session, file) }
                    catch { await c.shutdown(); throw error }
                    await c.shutdown()
                }
            }
        }
    }

    private func until(_ condition: @MainActor () -> Bool, at line: UInt = #line) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < limit {
            try Task.checkCancellation()
            await Task.yield()
        }
        try #require(condition(), "unsatisfied condition at line \(line)")
    }

    @Test func nativeStallSurvivesSeekAndLoopMasks() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            try await c.open(.init(source: .url(file), autoplay: true, enginePreference: .avfoundation))
            let engine = c.avEngine
            try await until { engine.isSeekable && engine.state.isPlaying && engine.player.currentItem?.status == .readyToPlay }
            let item = try #require(engine.player.currentItem)
            // Native starvation leaves the transport paused, not the user's play intent.
            engine.player.pause()
            engine.seek(to: 6)
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            #expect(!engine.isWaitingForData)
            try await until {
                abs(engine.currentTime - 6) < 0.5 && Mirror(reflecting: engine).descendant("seeking") as? Bool == false
            }
            #expect(engine.isWaitingForData)
            engine.setABRepeat(start: 2, end: 14)
            let tick = try #require(engine.makeLoopBoundaryTick())
            let jumped = tick(15)
            try #require(jumped)
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            #expect(!engine.isWaitingForData)
            try await until {
                abs(engine.player.currentTime().seconds - 2) < 0.5 &&
                Mirror(reflecting: engine).descendant("loopSeekPending") as? Bool == false
            }
            #expect(engine.isWaitingForData)
            engine.clearABRepeat()
            engine.pause()
            #expect(!engine.isWaitingForData)
        }
    }

    @Test func cancelledHoldDoesNotSubmitASeek() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            try await c.open(.init(source: .url(file), autoplay: true, enginePreference: .avfoundation))
            let engine = c.avEngine
            try await until { engine.isSeekable && engine.state.isPlaying && engine.player.currentItem?.status == .readyToPlay }
            try #require(engine.beginPlaybackHold(.backward, nativeReverse: false))
            let work = Task { @MainActor in await engine.seekDuringPlaybackHold(to: 12) }
            work.cancel()
            let moved = await work.value
            #expect(!moved)
            #expect(engine.currentTime < 10)
            engine.endPlaybackHold(resume: false)
        }
    }

    private func route(in session: FlayerSession, singleLine: Bool = false) throws -> URL {
        let provider = try #require(FlayerPreferencesStore.shared.value.vodSources.first)
        let name = "晴空物语"
        let episodes = [1, 2].map { index in
            VodEpisode(number: index, label: "E\(index)", streamURL: URL(string: "https://fixture.invalid/\(index).m3u8")!)
        }
        let title = VodTitle(id: "fixture", titleKey: VodIdentity.titleKey(title: name, year: 2026), title: name, year: 2026,
            offers: [.init(source: provider, vodID: "a", title: name, year: 2026, lines: [
                .init(index: 0, name: "A", episodes: episodes),
                .init(index: 1, name: "B", episodes: singleLine ? [] : episodes)
            ], detailLoaded: true)])
        let a = VodLineSelection(sourceID: provider.id, vodID: "a", lineName: "A", lineIndex: 0)
        return try #require(session.vod.playbackSource(for: title, episode: 1, line: a)?.url)
    }

    @Test(arguments: [true, false]) func lineReopenKeepsIntentAndEngine(playing: Bool) async throws {
        try await withPlayer { session, _ in
            let c = session.controller
            let url = try route(in: session)
            var opens = 0
            c.scriptedEngineOpen = { engine, _ in
                opens += 1
                c.model.media = .init(title: "晴空物语", sourceURL: url, engine: engine, renderer: "fixture")
                c.model.phase = c.userWantsPlayback ? .playing : .paused
            }
            try await c.open(.init(source: .url(url), autoplay: playing, enginePreference: .avfoundation))
            try #require(c.userWantsPlayback == playing)
            var tried = Set<VodLineSelection>()
            let accepted = VodLinePlayback.leaveStalledLine(session: session, tried: &tried)
            try #require(accepted)
            try await until { !session.vod.isSwitchingLine }
            #expect(opens == 2)
            #expect(c.userWantsPlayback == playing)
            #expect(c.lastOpenRequest?.enginePreference == .avfoundation)
            #expect(c.model.engine == .avfoundation)
        }
    }

    private func watcher(for session: FlayerSession) throws -> VodStallWatcher {
        _ = session.vod
        let watcher = Mirror(reflecting: session).children.compactMap { $0.value as? VodStallWatcher }.first
        return try #require(watcher)
    }

    private func timer(_ watcher: VodStallWatcher) -> Task<Void, Never>? {
        Mirror(reflecting: watcher).descendant("deadline") as? Task<Void, Never>
    }

    @Test func seekDoesNotLoseAnOngoingStall() async throws {
        try await withPlayer { session, _ in
            let c = session.controller
            let url = try route(in: session)
            let watcher = try self.watcher(for: session)
            c.scriptedEngineOpen = { engine, _ in
                c.model.media = .init(title: "晴空物语", sourceURL: url, engine: engine, renderer: "fixture")
                c.model.phase = .playing
            }
            try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .avfoundation))
            watcher.sync(session: session)
            c.model.phase = .buffering(progress: nil)
            watcher.sync(session: session)
            let first = try #require(timer(watcher))
            let epoch = session.ui.danmakuEpoch
            c.seek(.absolute(8))
            try await until { session.ui.danmakuEpoch != epoch }
            #expect(first.isCancelled)
            #expect(timer(watcher) != nil)
            watcher.sync(session: session)
            #expect(timer(watcher) != nil)
            c.model.phase = .paused
            watcher.sync(session: session)
            #expect(timer(watcher) == nil)
        }
    }

    @Test(arguments: [false, true]) func openingGateRechecksWithoutAnotherPhaseEvent(switchLine: Bool) async throws {
        try await withPlayer { session, _ in
            let c = session.controller
            let url = try route(in: session)
            let watcher = try self.watcher(for: session)
            var opens = 0
            c.scriptedEngineOpen = { engine, _ in
                opens += 1
                c.model.media = .init(title: "晴空物语", sourceURL: url, engine: engine, renderer: "fixture")
                c.model.phase = .playing
                watcher.sync(session: session)
                if switchLine && opens == 1 { return }
                #expect(session.vod.isSwitchingLine == switchLine)
                c.model.phase = .buffering(progress: nil)
                watcher.sync(session: session)
                #expect(c.hasOpenInFlight)
                #expect(self.timer(watcher) == nil)
                await Task.yield()
            }
            try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .avfoundation))
            if switchLine {
                var tried = Set<VodLineSelection>()
                let accepted = VodLinePlayback.leaveStalledLine(session: session, tried: &tried)
                try #require(accepted)
                try await until { !session.vod.isSwitchingLine }
            }
            #expect(!c.hasOpenInFlight)
            #expect(opens == (switchLine ? 2 : 1))
            try await until { timer(watcher) != nil }
            let first = try #require(timer(watcher))
            watcher.sync(session: session)
            #expect(timer(watcher) == first)
        }
    }

    @Test(arguments: [true, false]) func onlyCompletedOpensPublish(failed: Bool) async throws {
        try await withPlayer { session, file in
            let c = session.controller
            var published: [URL] = []
            c.onNewItemOpened = { published.append($0) }
            c.scriptedEngineOpen = { engine, _ in
                c.model.media = .init(title: "晴空物语", sourceURL: file, engine: engine, renderer: "fixture")
                c.model.phase = failed ? .failed(.init(category: .decoderFailure, message: "fixture")) : .ended
            }
            await session.open(.init(source: .url(file), autoplay: false, enginePreference: .mpv)).value
            #expect(published == (failed ? [] : [file]))
            #expect(c.item.stage == (failed ? .failed : .ready))
        }
    }

    @Test(arguments: [true, false]) func pictureStopsAtBoundaryAndOnAbortedOpen(cancel: Bool) async throws {
        try await withPlayer { session, file in
            let c = session.controller
            c.stopPictureInPicture()
            let stored = Mirror(reflecting: c).children.compactMap { $0.value as? PlaybackPictureInPictureBridge }.first
            let bridge = try #require(stored)
            // The real bridge flushes and hides this layer on stop. Do not start a system PiP window.
            bridge.sampleLayer.isHidden = false
            var hiddenAtBoundary: Bool?
            let previous = c.onItemGenerationChanged
            c.onItemGenerationChanged = { same in
                if hiddenAtBoundary == nil { hiddenAtBoundary = bridge.sampleLayer.isHidden }
                previous?(same)
            }
            defer { c.onItemGenerationChanged = previous }
            c.scriptedEngineOpen = { _, _ in
                bridge.sampleLayer.isHidden = false
                if cancel { c.cancelOpen() }
                throw FlayerError(category: .decoderFailure, message: "fixture")
            }
            await session.open(.init(source: .url(file), enginePreference: .mpv)).value
            #expect(hiddenAtBoundary == true)
            #expect(bridge.sampleLayer.isHidden)
        }
    }

    @Test func stalePictureRequestDoesNotShowAnErrorOnANewGeneration() async throws {
        try await withPlayer { session, _ in
            let c = session.controller
            session.ui.options.osdMessages = true
            session.ui.osd = nil
            session.togglePictureInPicture()
            c.close()
            for _ in 0..<8 { await Task.yield() }
            #expect(session.ui.osd?.symbol != "pip")
            session.ui.osd = nil
            session.togglePictureInPicture()
            try await until { session.ui.osd?.symbol == "pip" }
        }
    }

    @Test func missingSeekCallbacksUnmaskAndLateRepliesCannotChangePosition() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            try await c.open(.init(source: .url(file), autoplay: true, enginePreference: .avfoundation))
            let engine = c.avEngine
            try await until { engine.isReadyForPlayback && engine.isSeekable && engine.state.isPlaying }
            let item = try #require(engine.player.currentItem)
            engine.player.pause()
            var replies = [@Sendable (Bool) -> Void]()
            engine.transportSeekPerformer = { _, _, reply in replies.append(reply) }
            defer { engine.transportSeekPerformer = nil }
            engine.seek(to: 12)
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            try #require(replies.count == 1)
            #expect(!engine.isWaitingForData)
            try await until { engine.isWaitingForData }
            engine.setABRepeat(start: 7, end: 20)
            let tick = try #require(engine.makeLoopBoundaryTick())
            let jumped = tick(22)
            try #require(jumped)
            try #require(replies.count == 2)
            #expect(!engine.isWaitingForData)
            replies[0](true)
            await Task.yield()
            #expect(engine.currentTime < 5)
            #expect(!engine.isWaitingForData)
            try await until { engine.isWaitingForData }
            engine.clearABRepeat()
            engine.pause()
            replies[1](true)
            await Task.yield()
            #expect(engine.currentTime < 5)
            #expect(!engine.isWaitingForData)
        }
    }

    @Test(arguments: [0, 1, 2]) func rewindReplyMissingOrReplaced(exit: Int) async throws {
        try await withPlayer { session, file in
            let c = session.controller
            try await c.open(.init(source: .url(file), autoplay: true, startTime: 15, enginePreference: .avfoundation))
            let engine = c.avEngine
            try await until { engine.isReadyForPlayback && engine.state.isPlaying && c.model.position > 10 && c.model.phase == .playing && c.model.capabilities.canSeek }
            var callback: (@Sendable (Bool) -> Void)?
            engine.transportSeekPerformer = { _, _, reply in callback = reply }
            defer { engine.transportSeekPerformer = nil }
            var clock = 100.0
            c.playbackClock = { clock }
            let item = try #require(engine.player.currentItem)
            let native = item.canPlayFastReverse
            print("synthetic WAV canPlayFastReverse=\(native)")
            if native {
                // With native reverse no seek is necessary; verify the default choice first.
                try #require(c.beginHoldPlayback(.backward) == .started(rate: 2))
                c.endHoldPlayback()
                await c.waitForHoldPlaybackToFinish()
                #expect(callback == nil)
            }
            // Only the fallback transport has a seek reply to cancel or lose.
            c.nativeReverseAvailable = { _ in false }
            try #require(c.beginHoldPlayback(.backward) == .started(rate: 2))
            clock += 3
            c.endHoldPlayback()
            try await until { callback != nil }
            let old = try #require(callback)
            if exit == 0 {
                try await until { engine.player.rate > 0 }
            } else if exit == 1 {
                c.pause()
                #expect(Mirror(reflecting: engine).descendant("holdSeekReply") as? CheckedContinuation<Bool, Never> == nil)
                try await until { c.model.phase == .paused }
                #expect(!c.userWantsPlayback)
            } else {
                let other = file.deletingLastPathComponent().appendingPathComponent("星环战记.wav")
                try FileManager.default.copyItem(at: file, to: other)
                try await c.open(.init(source: .url(other), autoplay: false, enginePreference: .avfoundation))
                #expect(c.model.media?.sourceURL == other)
            }
            await c.waitForHoldPlaybackToFinish()
            #expect(c.holdPlayback.direction == nil)
            old(true)
            await Task.yield()
            if exit == 2 {
                #expect(engine.currentTime < 5)
            } else {
                #expect(engine.currentTime > 10)
            }
        }
    }

    @Test func be4RejectedLiveOpenLeavesNoWatchdog() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            let host = "room.fixture.invalid"
            let page = try #require(URL(string: "https://\(host)/watch/1"))
            let adapter = QualityFixtureAdapter(host: host, status: .live) {
                [LiveStreamCandidate(id: "local", variantID: "a", label: "时轨之门",
                                     url: file, transport: .http, lineID: "a")]
            }
            c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                session: c.liveHTTPSession, capabilities: .init())
            var published: [URL] = []
            c.onNewItemOpened = { published.append($0) }
            var reachedReady = false
            c.willCommitOpen = {
                reachedReady = c.item.stage == .ready && c.model.live != nil && c.mpv != nil
                c.model.phase = .failed(.init(category: .decoderFailure, message: "fixture"))
            }
            defer { c.willCommitOpen = nil }
            do {
                try await c.open(.init(source: .url(page), autoplay: true, enginePreference: .mpv))
                Issue.record("Rejected live room returned success")
            } catch let error as FlayerError { #expect(error.category == .decoderFailure) }
            try #require(reachedReady)
            #expect(c.item.stage == .failed)
            #expect(published.isEmpty)
            let watchdog = Mirror(reflecting: c).descendant("liveWatchdog") as? Task<Void, Never>
            #expect(watchdog == nil || watchdog?.isCancelled == true)
        }
    }

    @Test func be4NativeFailureBeforeProjectionRejectsHistoryAndPublication() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            c.configuration.persistHistory = true
            var published: [URL] = []
            c.onNewItemOpened = { published.append($0) }
            var reachedReady = false
            c.willCommitOpen = {
                guard let item = c.avEngine.player.currentItem else { return }
                reachedReady = c.item.stage == .ready && item.status == .readyToPlay
                // The real KVO failure publisher runs now; Combine has not projected it yet.
                c.avEngine.reportItemFailure(item, isLocal: true)
                if case .failed = c.avEngine.state {} else { Issue.record("Native failure absent") }
                if case .failed = c.model.phase { Issue.record("Failure already projected") }
            }
            defer { c.willCommitOpen = nil }
            do {
                try await c.open(.init(source: .url(file), autoplay: false, enginePreference: .avfoundation))
                Issue.record("Native failure returned success")
            } catch let error as FlayerError { #expect(error.category == .decoderFailure) }
            try #require(reachedReady)
            #expect(c.item.stage == .failed)
            #expect(published.isEmpty)
            #expect(c.library.history.isEmpty)
            #expect(c.library.item(for: file)?.lastPlayed == nil)
        }
    }

    @Test func be4ExpiredLoopMaskDoesNotRearmEveryBoundarySample() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            try await c.open(.init(source: .url(file), autoplay: true, enginePreference: .avfoundation))
            let engine = c.avEngine
            try await until { engine.isReadyForPlayback && engine.isSeekable && engine.state.isPlaying }
            let item = try #require(engine.player.currentItem)
            engine.player.pause()
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            var replies = [@Sendable (Bool) -> Void]()
            engine.transportSeekPerformer = { _, _, reply in replies.append(reply) }
            defer { engine.transportSeekPerformer = nil }
            engine.setABRepeat(start: 2, end: 20)
            let tick = try #require(engine.makeLoopBoundaryTick())
            // Deliver the actual deadline synchronously, keeping a paused AV clock and
            // the delayed native replies separate from the boundary observer samples.
            for time in [21.0, 21, 21, 24, 26, 28] {
                if tick(time) {
                    #expect(!engine.isWaitingForData)
                    let expiry = try #require(Mirror(reflecting: engine).descendant("seekDeadline") as? DispatchWorkItem)
                    expiry.perform()
                    #expect(engine.isWaitingForData)
                }
                if time == 21 { #expect(replies.count == 1) }
            }
            #expect(replies.count == 2) // one controlled retry, not a permanent freeze
            let below = tick(14), crossed = tick(21)
            #expect(!below && crossed)
            let current = try #require(replies.last)
            let expiry = try #require(Mirror(reflecting: engine).descendant("seekDeadline") as? DispatchWorkItem)
            expiry.perform()
            let before = replies.count
            current(true)
            try await until { replies.count > before || tick(21) }
            #expect(replies.count == before + 1)
            engine.setABRepeat(start: 4, end: 16)
            let fresh = try #require(engine.makeLoopBoundaryTick())
            let staleJump = tick(25), newJump = fresh(25)
            #expect(!staleJump && newJump)
            engine.clearABRepeat()
        }
    }

    @Test func be4PauseBetweenAutomaticSwitchAndQueuedReopenWins() async throws {
        try await withPlayer { session, _ in
            let c = session.controller
            let url = try route(in: session)
            var intents: [Bool] = []
            c.scriptedEngineOpen = { engine, _ in
                intents.append(c.userWantsPlayback)
                c.model.media = .init(title: "晴空物语", sourceURL: url, engine: engine, renderer: "fixture")
                c.model.phase = c.userWantsPlayback ? .playing : .paused
            }
            try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .avfoundation))
            var tried = Set<VodLineSelection>()
            let accepted = VodLinePlayback.leaveStalledLine(session: session, tried: &tried)
            try #require(accepted)
            c.pause() // synchronous intent change before the queued MainActor reopen
            try #require(!c.userWantsPlayback)
            try await until { !session.vod.isSwitchingLine }
            #expect(intents == [true, false])
            #expect(!c.userWantsPlayback)
            #expect(c.lastOpenRequest?.enginePreference == .avfoundation)
        }
    }

    @Test func be4SpentStallSurvivesSeekMaskUntilClockMoves() async throws {
        try await withPlayer { session, _ in
            let c = session.controller
            let url = try route(in: session, singleLine: true)
            let watcher = try self.watcher(for: session)
            var now = 100.0
            c.playbackClock = { now }
            try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .avfoundation))
            let engine = c.avEngine
            try await until { engine.isSeekable && engine.state.isPlaying && c.model.phase == .playing }
            let item = try #require(engine.player.currentItem)
            engine.player.pause()
            watcher.sync(session: session)
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            try await until { c.model.phase == .buffering(progress: nil) }
            watcher.sync(session: session)
            try #require(timer(watcher) != nil)
            now += VodStallTracker.threshold + 1
            watcher.sync(session: session)
            try #require(timer(watcher) == nil && !session.vod.isSwitchingLine)

            var reply: (@Sendable (Bool) -> Void)?
            engine.transportSeekPerformer = { _, _, completion in reply = completion }
            defer { engine.transportSeekPerformer = nil }
            let epoch = session.ui.danmakuEpoch
            c.seek(.absolute(8))
            try await until { reply != nil && epoch != session.ui.danmakuEpoch && c.model.phase == .playing }
            watcher.sync(session: session)
            reply?(false)
            try await until { c.model.phase == .buffering(progress: nil) }
            watcher.sync(session: session)
            #expect(timer(watcher) == nil)
            let stopped = c.model.position
            engine.player.play()
            try await until { c.model.phase == .playing && c.model.position > stopped + 0.3 }
            engine.player.pause()
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            try await until { c.model.phase == .buffering(progress: nil) }
            watcher.sync(session: session)
            #expect(timer(watcher) != nil)
        }
    }

    @Test func be4CurrentFailedPictureRequestShowsNotice() async throws {
        try await withPlayer { session, file in
            let c = session.controller
            c.scriptedEngineOpen = { engine, _ in
                c.model.media = .init(title: "晴空物语", sourceURL: file, engine: engine, renderer: "fixture")
                c.model.phase = .failed(.init(category: .decoderFailure, message: "fixture"))
            }
            await session.open(.init(source: .url(file), autoplay: false, enginePreference: .avfoundation)).value
            try #require(c.item.stage == .failed && c.model.media != nil)
            session.ui.options.osdMessages = true
            session.ui.osd = nil
            session.togglePictureInPicture()
            try await until { session.ui.osd?.symbol == "pip" }
            #expect(!c.isPictureInPictureActive)
        }
    }
}
