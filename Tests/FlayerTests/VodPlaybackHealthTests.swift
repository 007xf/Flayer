import Foundation
import Observation
import Testing
@testable import Flayer

@MainActor @Suite("Playback health belongs to the selected source, not to API cooldown", .serialized)
struct VodPlaybackHealthTests {
    private struct FixtureDrive: RemoteDriveResolving {
        let file: URL
        func owns(_ url: URL) -> Bool { VodURLCodec.decode(url) != nil }
        func driveID(of url: URL) -> String? { owns(url) ? VodIdentity.driveID : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { MediaSource(url: file) }
    }

    private func withSession(seconds: Int = 1, _ body: (FlayerSession, VodTitle, URL) async throws -> Void) async throws {
        let dir = try ArtworkTestSupport.scratchFolder("vod-health")
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: dir)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
                let sources = try ["alpha", "beta"].map { try VodSource(address: "https://\($0).example.invalid") }
                prefs.value.vodEnabled = true
                prefs.value.persistHistory = false
                prefs.value.vodSources = sources
                prefs.value.vodSupply.options.healthEnabled = true
                try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                    let file = dir.appendingPathComponent("fixture.wav")
                    try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: Array(repeating: 0, count: 32_000 * seconds))).write(to: file)
                    let drive = FixtureDrive(file: file)
                    let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"), drives: drive)
                    defer { library.close() }
                    let playlist = PlaylistStore(fileURL: dir.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
                    var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
                        audioEnabled: false, persistHistory: false, playbackRangeStorageURL: nil)
                    config.displayCapabilityOverride = .sdr
                    config.similarFiles = .selected
                    config.autoReuseTranscripts = false
                    let c = PlaybackCoordinator(configuration: config, playlist: playlist, library: library)
                    c.drives = drive
                    let session = FlayerSession(controller: c)
                    session.attachedPreferences = prefs
                    let name = "晴空物语" // l10n-ignore
                    let episodes = [1, 2].map { n in
                        VodEpisode(number: n, label: "E\(n)", streamURL: URL(string: "https://media.example.invalid/\(n).mp4")!)
                    }
                    let offers = sources.map {
                        VodOffer(source: $0, vodID: "fixture", title: name, year: 2025,
                                 lines: [.init(index: 0, name: "1", episodes: episodes)], detailLoaded: true)
                    }
                    let title = VodTitle(id: "open", titleKey: VodIdentity.titleKey(title: name, year: 2025), title: name, year: 2025, offers: offers)
                    let store = session.vod
                    store.playbackHasRoute = { true }
                    defer { store.itemStore.close() }
                    let line = VodDetailRules.selection(offers[0], offers[0].lines[0])
                    let url = try #require(store.playbackSource(for: title, episode: 1, line: line)?.url)
                    do { try await body(session, title, url) }
                    catch { await c.shutdown(); throw error }
                    await c.shutdown()
                }
            }
        }
    }

    private func sessionWatcher(_ session: FlayerSession) throws -> VodStallWatcher {
        try #require(Mirror(reflecting: session).children.compactMap { $0.value as? VodStallWatcher }.first)
    }

    @Test func aFailedStretchChecksTheRouteOnlyUntilItIsRecorded() async throws {
        try await withSession { session, title, url in
            let c = session.controller, store = session.vod, id = title.offers[0].source.id
            let watcher = try sessionWatcher(session)
            var route = false, routeQueries = 0
            store.playbackHasRoute = { routeQueries += 1; return route }
            c.scriptedEngineOpen = { _, _ in throw FlayerError(category: .decoderFailure, message: "fixture") }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            try #require(c.item.stage == .failed)
            watcher.sync(session: session)
            #expect(routeQueries > 0 && store.sourceHealth[id]?.playback == nil)
            route = true
            watcher.sync(session: session)
            let afterFirstRecord = routeQueries
            try #require(store.sourceHealth[id]?.playback == .init(cause: .openFailure, count: 1))
            for _ in 0..<32 { watcher.sync(session: session) }
            #expect(routeQueries == afterFirstRecord)
            #expect(store.sourceHealth[id]?.playback?.count == 1)
        }
    }

    @Test func catalogueAndPlaybackOutcomesDoNotOverwriteEachOther() async throws {
        try await withSession { session, title, url in
            let c = session.controller, store = session.vod, id = title.offers[0].source.id
            let now = Date()
            store.recordSupplyHealth([(id,nil), (id,.timeout), (id,.timeout), (id,.timeout)], now: now)
            let before = try #require(store.sourceHealth[id])
            let retry = try #require(before.retryAt)
            c.scriptedEngineOpen = { _, _ in throw FlayerError(category: .decoderFailure, message: "fixture") }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            let marked = try #require(store.sourceHealth[id])
            #expect(marked.playback == .init(cause: .openFailure, count: 1))
            #expect(marked.successes == before.successes && marked.failures == before.failures)
            #expect(marked.consecutiveFailures == before.consecutiveFailures && marked.cooldownLevel == before.cooldownLevel)
            #expect(marked.retryAt == before.retryAt && marked.lastFailureAt == before.lastFailureAt && marked.lastSuccessAt == before.lastSuccessAt)
            store.recordSupplyHealth([(id,nil)], now: retry.addingTimeInterval(1))
            #expect(store.sourceHealth[id]?.successes == before.successes + 1)
            #expect(store.sourceHealth[id]?.retryAt == nil && store.sourceHealth[id]?.playback == marked.playback)
        }
    }

    @Test func manualLineStillWinsAfterAnOrdinaryPlaybackFault() async throws {
        try await withSession { session, title, url in
            let c = session.controller, store = session.vod
            let offer = title.offers[0], line = VodDetailRules.selection(offer, offer.lines[0])
            store.switchLine(line, for: title, reopenIfPlaying: false)
            c.scriptedEngineOpen = { _, _ in throw FlayerError(category: .decoderFailure, message: "fixture") }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            try #require(store.sourceHealth[offer.source.id]?.playback == .init(cause: .openFailure, count: 1))
            #expect(store.decisions(for: title, episode: 1, honorManual: false).first?.sourceID == title.offers[1].source.id)
            let first = try #require(store.decisions(for: title, episode: 1, honorManual: true).first)
            #expect(first.line == line && first.reason == .manuallyPreferred)
            #expect(store.chosenLine(for: title, episode: 1) == line)
        }
    }

    // Arm the shipping observable; the deadline ends a missing-event test without polling or sleeping.
    private func observes(_ condition: () -> Bool, within seconds: TimeInterval) async -> Bool {
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { signal.finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { signal.finish() }
        var iterator = events.makeAsyncIterator()
        while true {
            let reached = withObservationTracking { condition() } onChange: { signal.yield(()) }
            if reached { return true }
            guard await iterator.next() != nil else { return condition() }
        }
    }

    @Test func onlyForwardTransportProgressClearsThePlaybackMark() async throws {
        try await withSession(seconds: 4) { session, title, url in
            let c = session.controller, store = session.vod, id = title.offers[0].source.id
            let watcher = try sessionWatcher(session)
            c.scriptedEngineOpen = { _, _ in throw FlayerError(category: .decoderFailure, message: "fixture") }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            try #require(store.sourceHealth[id]?.playback?.cause == .openFailure)
            c.scriptedEngineOpen = { engine, _ in
                c.model.media = .init(title: title.title, sourceURL: url, engine: engine, renderer: "fixture")
                c.model.duration = 4
                c.model.capabilities.canSeek = true
                c.model.phase = .playing
            }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            watcher.sync(session: session)
            try #require(c.model.phase == .playing)
            #expect(store.sourceHealth[id]?.playback?.cause == .openFailure)
            let revision = c.playbackProgressRevision
            let beforeSeek = session.ui.danmakuEpoch
            c.seek(.absolute(1))
            // This increments only after the session has consumed .seeked and called watcher.afterSeek.
            let didSeek = await observes({ session.ui.danmakuEpoch != beforeSeek }, within: 2)
            try #require(didSeek)
            #expect(c.playbackProgressRevision == revision && store.sourceHealth[id]?.playback?.cause == .openFailure)

            // Play real samples from the temporary synthesized WAV through the same VOD identity.
            // No UI, network, credentials, or user's media. The ordinary session observer must clear this.
            c.scriptedEngineOpen = nil
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            let recovered = await observes({ store.sourceHealth[id]?.playback == nil }, within: 8)
            #expect(c.playbackProgressRevision > revision)
            #expect(recovered && store.sourceHealth[id]?.playback == nil)
        }
    }

    @Test func failedVODOpenShowsAnIndependentHealthRecord() async throws {
        try await withSession { session, title, url in
            let c = session.controller
            c.scriptedEngineOpen = { _, _ in throw FlayerError(category: .decoderFailure, message: "fixture") }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            try #require(c.item.stage == .failed)
            let id = title.offers[0].source.id
            let h = try #require(session.vod.sourceHealth[id])
            #expect(h.consecutiveFailures == 0 && h.failures == 0 && h.retryAt == nil)
            let badge = try #require(VodSourceHealthModel.make(sourceID: id, in: session.vod))
            #expect(h.playback?.cause == .openFailure && h.playback?.count == 1)
            #expect(VodSourceHealthRules.badgeText(badge, now: .now) == FL("播放失败"))
            #expect(session.vod.decisions(for: title, episode: 1, honorManual: false).first?.sourceID == title.offers[1].source.id)
            // A repeated ordinary open of the same source/title/episode cannot count the same stretch again.
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            #expect(session.vod.sourceHealth[id]?.playback?.count == 1)
            // Independent API outcome/cooldown semantics; old input without playback still decodes.
            let old = try JSONDecoder().decode(VodSourceHealth.self, from: Data(#"{"successes":2,"failures":1}"#.utf8))
            #expect(old.successes == 2 && old.failures == 1 && old.playback == nil)
            session.vod.confirmedPlayback(sourceID: id)
            #expect(session.vod.sourceHealth[id]?.playback == nil)
            #expect(session.vod.sourceHealth[id]?.failures == 0)
            #expect(session.vod.decisions(for: title, episode: 1, honorManual: false).first?.sourceID == id)
            #expect(session.vod.sourceHealth[title.offers[1].source.id] == nil)
        }
    }

    @Test func noRouteOrDisabledDoesNotBlameTheSource() async throws {
        try await withSession { session, title, url in
            let c = session.controller
            c.scriptedEngineOpen = { _, _ in throw FlayerError(category: .network, message: "fixture") }
            session.vod.playbackHasRoute = { false }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            #expect(session.vod.sourceHealth[title.offers[0].source.id] == nil)
            session.attachedPreferences?.value.vodSupply.options.healthEnabled = false
            session.vod.playbackHasRoute = { true }
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            #expect(session.attachedPreferences?.value.vodSupply.health[title.offers[0].source.id] == nil)
        }
    }

    @Test func stalledStretchCountsOnceEvenAfterTheFallbackCannotOpen() async throws {
        try await withSession { session, title, url in
            let c = session.controller, store = session.vod, watcher = try sessionWatcher(session)
            let original = title.offers[0].source.id, other = title.offers[1].source.id
            var clock = 10.0, fallbackOpens = 0
            c.playbackClock = { clock }
            c.scriptedEngineOpen = { engine, _ in
                if store.storedItem(for: url)?.sourceID == other {
                    fallbackOpens += 1
                    throw FlayerError(category: .decoderFailure, message: "fixture")
                }
                c.model.media = .init(title: title.title, sourceURL: url, engine: engine, renderer: "fixture")
                c.model.phase = .playing
            }
            @MainActor func passStallThreshold() {
                watcher.sync(session: session)
                c.model.phase = .buffering(progress: nil)
                watcher.sync(session: session)
                clock += VodStallTracker.threshold + 1
                watcher.sync(session: session)
            }

            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            passStallThreshold()
            try #require(store.sourceHealth[original]?.playback == .init(cause: .stall, count: 1))
            let returned = await observes({ !store.isSwitchingLine }, within: 2)
            try #require(returned && fallbackOpens > 0 && store.storedItem(for: url)?.sourceID == original)
            let before = c.playbackProgressRevision
            // Still the same title/episode/source: a failed alternative produced no forward samples.
            await session.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)).value
            for _ in 0..<32 { passStallThreshold() }
            #expect(c.playbackProgressRevision == before)
            #expect(store.sourceHealth[original]?.playback == .init(cause: .stall, count: 1))
            #expect(store.sourceHealth[other]?.playback == nil)
        }
    }

    @Test func leavingAStalledLineAttributesTheSourceThatWasLeft() async throws {
        try await withSession { session, title, url in
            let c = session.controller
            var clock = 10.0
            c.playbackClock = { clock }
            c.scriptedEngineOpen = { engine, _ in
                c.model.media = .init(title: title.title, sourceURL: url, engine: engine, renderer: "fixture")
                c.model.phase = .playing
            }
            try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
            let watcher = try #require(Mirror(reflecting: session).children.compactMap { $0.value as? VodStallWatcher }.first)
            watcher.sync(session: session)
            c.model.phase = .buffering(progress: nil)
            watcher.sync(session: session)
            clock += VodStallTracker.threshold + 1
            watcher.sync(session: session)
            let prior = title.offers[0].source.id
            let h = try #require(session.vod.sourceHealth[prior])
            #expect(h.playback == VodPlaybackHealth(cause: .stall, count: 1))
            // One continuous stalled stretch: both repeated passes and multiple elapsed thresholds.
            for _ in 0..<32 {
                clock += VodStallTracker.threshold + 1
                watcher.sync(session: session)
            }
            let after = try #require(session.vod.sourceHealth[prior])
            #expect(after.playback == .init(cause: .stall, count: 1))
            #expect(after.consecutiveFailures == 0 && after.failures == 0 && after.retryAt == nil)
            #expect(session.vod.sourceHealth[title.offers[1].source.id] == nil)
        }
    }
}
