import Foundation
import Testing
@testable import Flayer

@Suite("VOD playback gaps: synthetic clock, profiles and renderer", .serialized)
@MainActor struct VodPlaybackGapTests {
    private static func url(_ number: Int) -> URL {
        VodURLCodec.encode(.init(titleKey: "series", episodeNumber: number, displayName: "星环战记"))!
    }

    @MainActor private final class Player {
        let rig = PictureEffectControllerTests.Rig()
        var enabled = Set(VodPlayerFeature.allCases)
        var history = true
        var events: [VodPlayerEvent] = []
        var actions: [VodPlaybackBackend.SkipAction] = []
        var acceptsSeek = true
        var acceptsUndo = true
        lazy var backend: VodPlaybackBackend = {
            let b = VodPlaybackBackend(databaseURL: nil, enabled: { [weak self] in self?.enabled.contains($0) == true },
                                       historyAllowed: { [weak self] in self?.history == true })
            b.skipClock = rig.clock
            b.onEvent = { [weak self] in self?.events.append($0) }
            return b
        }()
        func sample(_ time: Double, generation: UInt64 = 1, episode: Int = 1) {
            let url = VodPlaybackGapTests.url(episode)
            let result = backend.tick(url: url, generation: generation, position: time,
                                      duration: 100, canSeek: true, currentRate: 1)
            if let target = result.seek {
                backend.beginSkip(url: url, generation: generation, from: time, to: target, duration: 100) {
                    [weak self] action in
                    guard let self else { return false }
                    self.actions.append(action)
                    switch action {
                    case .seek: return self.acceptsSeek
                    case .undo: return self.acceptsUndo
                    case .releaseEnd: return true
                    }
                }
            }
        }
        func advance(_ seconds: TimeInterval) async {
            await rig.clock.advance(by: seconds, settling: rig.controller)
        }
    }

    @Test func markingTheCurrentOutroWaitsUntilTheNextEpisode() throws {
        let p = Player()
        p.sample(84)
        try p.backend.profiles.setMarkers(.init(introEnd: 4, outroStart: 84), for: "series")
        p.sample(84.1)
        p.sample(95)
        #expect(p.actions.isEmpty && p.events.isEmpty)
        p.sample(0)
        #expect(p.actions == [.seek(4)])
        p.sample(84.1, generation: 2, episode: 2)
        #expect(p.backend.pendingSkipUndo?.isTerminal == true)
    }

    @Test func pausedMarkBeforeFirstTickUsesSaveTimeInsteadOfNextSeek() throws {
        let p = Player()
        p.backend.activeMarkContext = { (Self.url(1), 1, 95) }
        try p.backend.profiles.setMarkers(.init(outroStart: 95), for: "series")
        p.sample(95.25)
        #expect(p.backend.pendingSkipUndo == nil)
        p.backend.activeMarkContext = { (Self.url(1), 1, 10) }
        try p.backend.profiles.setMarkers(.init(outroStart: 88), for: "series")
        p.sample(90)
        #expect(p.backend.pendingSkipUndo?.isTerminal == true)
    }

    @Test func settingAMiddleOrIntroProtectsOnlyTheNewCurrentPassage() throws {
        let p = Player()
        p.sample(1)
        try p.backend.profiles.setMarkers(.init(introEnd: 4), for: "series")
        p.sample(2)
        p.sample(13)
        let markers = VodSkipPoints(introEnd: 4, middle: [.init(start: 13, end: 18), .init(start: 20, end: 22)])
        try p.backend.profiles.setMarkers(markers, for: "series")
        p.sample(13.1)
        #expect(p.events.isEmpty)
        p.sample(20.25)
        #expect(p.actions == [.seek(22)])
    }

    @Test func nonterminalUndoReturnsToOriginalTimeOnceEvenAcrossProfileRevisions() throws {
        for time in [1.25, 14.5] {
            let p = Player()
            let points = VodSkipPoints(introEnd: 4, middle: [.init(start: 13, end: 18)])
            try p.backend.profiles.setMarkers(points, for: "series")
            p.sample(time)
            let notice = try #require(p.backend.pendingSkipUndo)
            let target: Double = time < 4 ? 4 : 18
            #expect(notice.from == time && notice.to == target && !notice.isTerminal)
            #expect(notice.titleKey == "series" && notice.windowSeconds == 5)
            #expect(p.events == [.skipRequested(titleKey: "series", from: time, to: target), .skipUndoAvailable(notice)])
            #expect(!p.backend.undoSkip(UUID()))
            #expect(p.backend.undoSkip(notice.id))
            #expect(!p.backend.undoSkip(notice.id))
            #expect(p.actions == [.seek(target), .undo(time)])
            try p.backend.profiles.setMarkers(.init(introEnd: 3), for: "other")
            p.backend.refreshFeatures()
            p.sample(time)
            #expect(p.backend.pendingSkipUndo == nil)
            p.sample(time, generation: 2)
            #expect(p.backend.pendingSkipUndo != nil)
        }
    }

    @Test func refusedNonterminalSeekStaysSilentAndEligibleForTheNextSample() async throws {
        for (start, end) in [(1.0, 4.0), (14.0, 18.0)] {
            let p = Player()
            try p.backend.profiles.setMarkers(.init(introEnd: 4, middle: [.init(start: 13, end: 18)]), for: "series")
            p.acceptsSeek = false
            p.sample(start)
            #expect(p.actions == [.seek(end)])
            #expect(p.events.isEmpty && !p.backend.defersPlaybackEnd && p.backend.pendingSkipUndo == nil)
            p.acceptsSeek = true
            await p.advance(10)
            #expect(p.actions == [.seek(end)] && p.events.isEmpty)
            p.sample(start + 0.25)
            let notice = try #require(p.backend.pendingSkipUndo)
            p.sample(start + 0.5)
            #expect(p.actions == [.seek(end), .seek(end)])
            #expect(p.events == [.skipRequested(titleKey: "series", from: start + 0.25, to: end), .skipUndoAvailable(notice)])
        }
    }

    @Test func refusedTerminalExpiryRearmsOnlyAtALaterSample() async throws {
        for markers in [VodSkipPoints(outroStart: 80), .init(middle: [.init(start: 80, end: 100)])] {
            let p = Player()
            try p.backend.profiles.setMarkers(markers, for: "series")
            p.sample(81.5)
            let first = try #require(p.backend.pendingSkipUndo)
            p.sample(82.5)
            #expect(first.isTerminal && p.actions.isEmpty && p.backend.defersPlaybackEnd)
            #expect(p.events == [.skipRequested(titleKey: "series", from: 81.5, to: 100), .skipUndoAvailable(first)])
            p.acceptsSeek = false
            await p.advance(5)
            #expect(p.events.last == .skipUndoEnded(id: first.id))
            #expect(!p.backend.defersPlaybackEnd && !p.backend.undoSkip(first.id))
            p.acceptsSeek = true
            await p.advance(10)
            #expect(p.actions == [.seek(100), .releaseEnd] && p.events.count == 3)
            p.sample(90.5)
            let second = try #require(p.backend.pendingSkipUndo)
            #expect(second.id != first.id && second.from == 90.5 && second.isTerminal)
            await p.advance(5)
            p.sample(91)
            #expect(p.actions == [.seek(100), .releaseEnd, .seek(100), .releaseEnd])
            #expect(p.events == [.skipRequested(titleKey: "series", from: 81.5, to: 100),
                                 .skipUndoAvailable(first), .skipUndoEnded(id: first.id),
                                 .skipRequested(titleKey: "series", from: 90.5, to: 100),
                                 .skipUndoAvailable(second), .skipUndoEnded(id: second.id)])
            #expect(p.backend.pendingSkipUndo == nil)
        }
    }

    @Test func refusedTerminalSeekEndsOldNoticeBeforeReentrantReleaseSample() async throws {
        let p = Player()
        let url = Self.url(1)
        try p.backend.profiles.setMarkers(.init(outroStart: 80), for: "series")
        let tick = p.backend.tick(url: url, generation: 1, position: 81, duration: 100, canSeek: true, currentRate: 1)
        let target = try #require(tick.seek)
        p.backend.beginSkip(url: url, generation: 1, from: 81, to: target, duration: 100) { [weak p] action in
            p?.actions.append(action)
            if action == .releaseEnd { p?.sample(90) }
            return action != .seek(100)
        }
        let first = try #require(p.backend.pendingSkipUndo)
        await p.advance(5)
        let second = try #require(p.backend.pendingSkipUndo)
        #expect(second.id != first.id && second.windowSeconds == 5 && !p.backend.undoSkip(first.id))
        #expect(p.events == [.skipRequested(titleKey: "series", from: 81, to: 100),
                             .skipUndoAvailable(first), .skipUndoEnded(id: first.id),
                             .skipRequested(titleKey: "series", from: 90, to: 100), .skipUndoAvailable(second)])
        #expect(p.actions == [.seek(100), .releaseEnd])
        #expect(p.backend.undoSkip(second.id))
        #expect(p.events.last == .skipUndoEnded(id: second.id))
    }

    @Test func disablingSkipSwitchesEndsNoticesSynchronouslyWithoutARefresh() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-skip-switch")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("fixture.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("fixture.json")),
                                    library: library, installsCommandRuntime: false)
        let session = FlayerSession(controller: c)
        // A session can use the preference store without being its sole refresh recipient.
        session.attachedPreferences = prefs
        let b = session.vodPlayback
        let rig = PictureEffectControllerTests.Rig()
        b.skipClock = rig.clock
        let url = Self.url(1)
        let switches: [VodFeature?] = [.skipPoints, .midrollSkips, nil]
        for (index, feature) in switches.enumerated() {
            prefs.value.vodEnabled = true
            try prefs.setVodFeature(.skipPoints, enabled: true)
            try prefs.setVodFeature(.midrollSkips, enabled: true)
            let generation = UInt64(index + 1)
            var events: [VodPlayerEvent] = []
            var actions: [VodPlaybackBackend.SkipAction] = []
            b.onEvent = { events.append($0) }
            let points = feature == .midrollSkips ? VodSkipPoints(middle: [.init(start: 80, end: 100)])
                                                  : VodSkipPoints(outroStart: 80)
            try b.profiles.setMarkers(points, for: "series")
            let tick = b.tick(url: url, generation: generation, position: 81, duration: 100, canSeek: true, currentRate: 1)
            let target = try #require(tick.seek)
            b.beginSkip(url: url, generation: generation, from: 81, to: target, duration: 100) {
                actions.append($0)
                return true
            }
            let notice = try #require(b.pendingSkipUndo)
            if let feature { try prefs.setVodFeature(feature, enabled: false) }
            else { prefs.value.vodEnabled = false }
            // Check before any tick, getter, refresh, timer or cancellation.
            #expect(events == [.skipRequested(titleKey: "series", from: 81, to: 100),
                               .skipUndoAvailable(notice), .skipUndoEnded(id: notice.id)])
            #expect(actions == [.releaseEnd])
            #expect(!b.defersPlaybackEnd && b.pendingSkipUndo == nil)
            prefs.value.vodEnabled = true
            if let feature { try prefs.setVodFeature(feature, enabled: true) }
            #expect(!b.undoSkip(notice.id))
            b.refreshFeatures()
            await rig.clock.advance(by: 6, settling: rig.controller)
            #expect(events.count == 3 && actions == [.releaseEnd])
        }
        withExtendedLifetime(session) {} // Both the feature gate and the preferences observer hold it weakly.
        await c.shutdown()
    }

    private static func withSkipSession(
        _ exercise: @MainActor (FlayerSession, FlayerPreferencesStore, URL) throws -> Void
    ) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-skip-owner")
        defer { try? FileManager.default.removeItem(at: folder) }
        let shared = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("shared.json"))
        shared.value.vodEnabled = true
        try shared.setVodFeature(.skipPoints, enabled: true)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("fixture.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("fixture.json")),
                                    library: library, installsCommandRuntime: false)
        do {
            try FlayerPreferencesStore.$scopedStore.withValue(shared) {
                let session = FlayerSession(controller: c)
                let rig = PictureEffectControllerTests.Rig()
                session.vodPlayback.skipClock = rig.clock
                try exercise(session, shared, folder)
            }
        } catch {
            await c.shutdown()
            throw error
        }
        await c.shutdown()
    }

    private static func expectImmediateEnd(_ player: VodPlaybackBackend, generation: UInt64 = 1,
                                           after change: @MainActor () throws -> Void) throws {
        let url = Self.url(1)
        var events: [VodPlayerEvent] = []
        var actions: [VodPlaybackBackend.SkipAction] = []
        player.onEvent = { events.append($0) }
        try player.profiles.setMarkers(.init(outroStart: 80), for: "series")
        let tick = player.tick(url: url, generation: generation, position: 81, duration: 100, canSeek: true, currentRate: 1)
        let target = try #require(tick.seek)
        player.beginSkip(url: url, generation: generation, from: 81, to: target, duration: 100) {
            actions.append($0)
            return true
        }
        let notice = try #require(player.pendingSkipUndo)
        try change()
        // Nothing between the write and these assertions can poll or refresh the player.
        #expect(events == [.skipRequested(titleKey: "series", from: 81, to: 100),
                           .skipUndoAvailable(notice), .skipUndoEnded(id: notice.id)])
        #expect(actions == [.releaseEnd])
        #expect(!player.defersPlaybackEnd && !player.undoSkip(notice.id))
    }

    @Test func changingHistoryInEitherDirectionImmediatelyEndsTheOldMode() async throws {
        try await Self.withSkipSession { session, _, _ in
            for generation: UInt64 in [1, 2] {
                try Self.expectImmediateEnd(session.vodPlayback, generation: generation) {
                    session.controller.configuration.persistHistory.toggle()
                }
            }
        }
    }

    @Test func replacingTheSessionFeatureGateImmediatelyEndsTheNotice() async throws {
        try await Self.withSkipSession { session, _, _ in
            try Self.expectImmediateEnd(session.vodPlayback) {
                session.vodPlayerFeatureEnabled = { _ in false }
            }
        }
    }

    @Test func swappingAttachedStoresMovesExactlyOneLiveRegistration() async throws {
        try await Self.withSkipSession { session, shared, folder in
            let attached = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("attached.json"))
            attached.value = shared.value
            let disabled = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("disabled.json"))
            let player = session.vodPlayback
            try Self.expectImmediateEnd(player) {
                #expect(shared.skipUndoPlayers.contains(player))
                session.attachedPreferences = attached
                #expect(!shared.skipUndoPlayers.contains(player) && attached.skipUndoPlayers.contains(player))
                session.attachedPreferences = nil
                #expect(shared.skipUndoPlayers.contains(player) && !attached.skipUndoPlayers.contains(player))
                session.attachedPreferences = attached
                session.attachedPreferences = disabled
            }
            #expect(!shared.skipUndoPlayers.contains(player) && !attached.skipUndoPlayers.contains(player))
            #expect(!disabled.skipUndoPlayers.contains(player))
        }
    }

    @Test func releasedWeakStoreRechecksAndObservesTheSharedFallback() async throws {
        try await Self.withSkipSession { session, shared, folder in
            let player = session.vodPlayback
            for generation: UInt64 in [1, 2] {
                shared.value.vodEnabled = true
                var store: FlayerPreferencesStore? = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("weak.json"))
                store?.value = shared.value
                weak var released = store
                session.attachedPreferences = store
                try Self.expectImmediateEnd(player, generation: generation) {
                    #expect(store?.skipUndoPlayers.contains(player) == true && !shared.skipUndoPlayers.contains(player))
                    if generation == 1 { shared.value.vodEnabled = false }
                    store = nil
                    #expect(released == nil && session.attachedPreferences == nil)
                    if generation == 2 {
                        #expect(shared.skipUndoPlayers.contains(player))
                        shared.value.vodEnabled = false
                    }
                }
                #expect(!shared.skipUndoPlayers.contains(player))
            }
        }
    }

    @Test func expiryAndCancellationUnregisterPlayerFromPreferencesStore() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-skip-unregister")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        try prefs.setVodFeature(.skipPoints, enabled: true)
        try prefs.setVodFeature(.midrollSkips, enabled: true)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("fixture.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("fixture.json")),
                                    library: library, installsCommandRuntime: false)
        let session = FlayerSession(controller: c)
        session.attachedPreferences = prefs
        let b = session.vodPlayback
        let rig = PictureEffectControllerTests.Rig()
        b.skipClock = rig.clock
        let url = Self.url(1)
        var events: [VodPlayerEvent] = []
        b.onEvent = { events.append($0) }
        try b.profiles.setMarkers(.init(introEnd: 5, outroStart: 80, middle: [.init(start: 5, end: 10)]), for: "series")

        func trigger(generation: UInt64, position: Double) throws -> VodSkipUndo {
            let tick = b.tick(url: url, generation: generation, position: position, duration: 100, canSeek: true, currentRate: 1)
            let target = try #require(tick.seek)
            b.beginSkip(url: url, generation: generation, from: position, to: target, duration: 100) { _ in true }
            return try #require(b.pendingSkipUndo)
        }

        // Overlapping notices: expiring only the first keeps registration; expiring the last unregisters.
        let first = try trigger(generation: 1, position: 1)
        #expect(prefs.skipUndoPlayers.contains(b))
        await rig.clock.advance(by: 1, settling: rig.controller)
        let second = try trigger(generation: 1, position: 6)
        #expect(first.id != second.id && prefs.skipUndoPlayers.contains(b))
        await rig.clock.advance(by: 4, settling: rig.controller)
        #expect(events.contains(.skipUndoEnded(id: first.id)))
        #expect(b.pendingSkipUndo == second && prefs.skipUndoPlayers.contains(b))
        await rig.clock.advance(by: 1, settling: rig.controller)
        #expect(events.last == .skipUndoEnded(id: second.id))
        #expect(b.pendingSkipUndo == nil && !prefs.skipUndoPlayers.contains(b))

        // Cancellation also unregisters the player from the preferences store.
        let cancelled = try trigger(generation: 2, position: 81)
        #expect(prefs.skipUndoPlayers.contains(b))
        b.cancelSkipUndo()
        #expect(events.last == .skipUndoEnded(id: cancelled.id))
        #expect(b.pendingSkipUndo == nil && !prefs.skipUndoPlayers.contains(b))

        withExtendedLifetime(session) {}
        await c.shutdown()
    }

    @Test func disablingMidrollPreservesAnOverlappingOutroAndItsDeadline() async throws {
        let p = Player()
        try p.backend.profiles.setMarkers(.init(outroStart: 80, middle: [.init(start: 70, end: 80)]), for: "series")
        p.sample(71)
        let middle = try #require(p.backend.pendingSkipUndo)
        await p.advance(1)
        p.sample(81)
        let outro = try #require(p.backend.pendingSkipUndo)
        #expect(middle.id != outro.id && outro.isTerminal)
        await p.advance(1)
        p.enabled.remove(.midrollSkips)
        p.backend.skipPermissionsDidChange()
        #expect(p.events.last == .skipUndoEnded(id: middle.id))
        p.backend.refreshFeatures()
        #expect(!p.backend.undoSkip(middle.id) && p.backend.pendingSkipUndo == outro)
        await p.advance(3)
        #expect(p.backend.defersPlaybackEnd && p.actions == [.seek(80)])
        await p.advance(1)
        #expect(p.actions == [.seek(80), .seek(100), .releaseEnd])
        #expect(p.events == [.skipRequested(titleKey: "series", from: 71, to: 80), .skipUndoAvailable(middle),
                             .skipRequested(titleKey: "series", from: 81, to: 100), .skipUndoAvailable(outro),
                             .skipUndoEnded(id: middle.id), .skipUndoEnded(id: outro.id)])
    }

    @Test func everyUndoExitEndsItsNoticeExactlyOnce() async throws {
        enum Exit: CaseIterable { case cancel, expiry, undo, reset, item, generation, disabled }
        for exit in Exit.allCases {
            let p = Player()
            try p.backend.profiles.setMarkers(.init(introEnd: 4), for: "series")
            p.sample(1)
            let notice = try #require(p.backend.pendingSkipUndo)
            switch exit {
            case .cancel: p.backend.cancelSkipUndo()
            case .expiry: await p.advance(5)
            case .undo:
                p.acceptsUndo = false
                #expect(!p.backend.undoSkip(notice.id))
                #expect(p.events.count == 2 && p.backend.pendingSkipUndo == notice)
                p.acceptsUndo = true
                #expect(p.backend.undoSkip(notice.id))
            case .reset: p.backend.reset()
            case .item: p.sample(10, episode: 2)
            case .generation: p.sample(10, generation: 2)
            case .disabled:
                p.enabled.remove(.skipPoints)
                p.backend.refreshFeatures()
            }
            #expect(!p.backend.defersPlaybackEnd && !p.backend.undoSkip(notice.id))
            #expect(p.events.last == .skipUndoEnded(id: notice.id))
            p.backend.cancelSkipUndo()
            p.backend.reset()
            await p.advance(6)
            #expect(p.events == [.skipRequested(titleKey: "series", from: 1, to: 4),
                                 .skipUndoAvailable(notice), .skipUndoEnded(id: notice.id)])
        }
    }

    @Test func synchronousCancellationCannotResurrectAnUndoButton() async throws {
        let p = Player()
        try p.backend.profiles.setMarkers(.init(outroStart: 80), for: "series")
        p.backend.onEvent = { [weak p] event in
            p?.events.append(event)
            if case .skipRequested = event {
                #expect(p?.backend.defersPlaybackEnd == true)
                #expect(p?.backend.pendingSkipUndo == nil)
                p?.backend.cancelSkipUndo()
            }
        }
        p.sample(81)
        await p.advance(6)
        #expect(p.events == [.skipRequested(titleKey: "series", from: 81, to: 100)])
        #expect(p.actions.isEmpty && !p.backend.defersPlaybackEnd)
    }

    @Test func terminalUndoDefersEOFAndCancelsTheFinalSeek() async throws {
        let p = Player()
        try p.backend.profiles.setMarkers(.init(outroStart: 90), for: "series")
        p.sample(99.5)
        let notice = try #require(p.backend.pendingSkipUndo)
        #expect(notice.isTerminal && notice.from == 99.5 && notice.to == 100)
        await p.advance(4.9)
        #expect(p.backend.defersPlaybackEnd && p.actions.isEmpty)
        #expect(p.backend.undoSkip(notice.id))
        await p.advance(1)
        p.sample(99.6)
        #expect(!p.backend.defersPlaybackEnd && p.backend.pendingSkipUndo == nil)
        #expect(p.actions == [.undo(99.5)])
    }

    @Test func timeoutCommitsOnlyTerminalSeeksAndEndsTheUndoWindow() async throws {
        let p = Player()
        try p.backend.profiles.setMarkers(.init(introEnd: 5, outroStart: 80), for: "series")
        p.sample(1)
        let intro = try #require(p.backend.pendingSkipUndo)
        await p.advance(5)
        #expect(!p.backend.undoSkip(intro.id))
        #expect(p.actions == [.seek(5), .releaseEnd])
        p.sample(80)
        let outro = try #require(p.backend.pendingSkipUndo)
        await p.advance(4.99)
        #expect(p.actions.count == 2 && p.backend.defersPlaybackEnd)
        await p.advance(0.02)
        #expect(p.actions == [.seek(5), .releaseEnd, .seek(100), .releaseEnd])
        #expect(!p.backend.defersPlaybackEnd && !p.backend.undoSkip(outro.id))
    }

    @Test func adjacentNoticesDoNotShortenEachOthersWindow() async throws {
        let p = Player()
        try p.backend.profiles.setMarkers(.init(introEnd: 5, middle: [.init(start: 5, end: 10)]), for: "series")
        p.sample(0.5)
        let first = try #require(p.backend.pendingSkipUndo)
        await p.advance(1)
        p.sample(5.5)
        let next = try #require(p.backend.pendingSkipUndo)
        #expect(first.id != next.id)
        #expect(p.backend.undoSkip(first.id))
        #expect(!p.backend.undoSkip(next.id))
        await p.advance(7)
        #expect(p.actions == [.seek(5), .seek(10), .undo(0.5)])
        #expect(p.events == [.skipRequested(titleKey: "series", from: 0.5, to: 5), .skipUndoAvailable(first),
                             .skipRequested(titleKey: "series", from: 5.5, to: 10), .skipUndoAvailable(next),
                             .skipUndoEnded(id: first.id), .skipUndoEnded(id: next.id)])
    }

    @Test func staleGenerationResetManualScrubAndFeatureChangesDoNotJump() async throws {
        for change in 0..<6 {
            let p = Player()
            try p.backend.profiles.setMarkers(.init(outroStart: 80), for: "series")
            p.sample(81)
            let notice = try #require(p.backend.pendingSkipUndo)
            switch change {
            case 0: p.sample(1, generation: 2)
            case 1: p.backend.reset()
            case 2: p.backend.cancelSkipUndo()
            case 3: p.enabled.remove(.skipPoints)
            case 4: p.history = false
            default: try p.backend.profiles.clearMarkers(for: "series")
            }
            if change != 5 { #expect(!p.backend.undoSkip(notice.id)) }
            await p.advance(6)
            #expect(!p.actions.contains(.seek(100)))
            #expect(!p.backend.defersPlaybackEnd)
        }
    }

    @Test func coordinatorProtectsNaturalEOFAndScrubbingCancelsAnOutro() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-gap")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("fixture.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("fixture.json")),
                                    library: library, installsCommandRuntime: false)
        let p = Player()
        c.vodPlayer = p.backend
        p.enabled.remove(.autoNextEpisode)
        var finished = 0
        c.onPlaybackFinished = { _ in finished += 1; return true }
        try p.backend.profiles.setMarkers(.init(outroStart: 95), for: "series")
        c.adoptOpenedItemForTesting(.init(url: Self.url(1), kind: .url))
        c.model.phase = .playing
        c.model.duration = 100
        c.model.capabilities.canSeek = true
        c.model.position = 99.5
        c.play() // Only sets playback intent; there is no native core in this fixture.
        c.sampleVodPlayback()
        let pending = try #require(p.backend.pendingSkipUndo)
        c.seek(.absolute(50))
        #expect(!p.backend.undoSkip(pending.id))
        #expect(p.events.last == .skipUndoEnded(id: pending.id))
        c.adoptOpenedItemForTesting(.init(url: Self.url(2), kind: .url))
        c.sampleVodPlayback()
        #expect(p.backend.pendingSkipUndo?.isTerminal == true)
        c.model.phase = .ended
        _ = c.applyVodSkip(.releaseEnd)
        await p.advance(4)
        for _ in 0..<10 { await Task.yield() }
        #expect(finished == 0)
        await p.advance(1)
        _ = await wait { finished != 0 }
        #expect(finished == 1 && !p.backend.defersPlaybackEnd)
        await c.shutdown()
    }

    @Test(arguments: [true, false])
    func undoFencesLateEOFFromTheOldPlayhead(untilFrame: Bool) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-restore")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("fixture.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("fixture.json")),
                                    library: library, installsCommandRuntime: false)
        let p = Player()
        c.vodPlayer = p.backend
        p.enabled.remove(.autoNextEpisode)
        var finished = 0
        c.onPlaybackFinished = { _ in finished += 1; return true }
        try p.backend.profiles.setMarkers(.init(outroStart: 95), for: "series")
        c.adoptOpenedItemForTesting(.init(url: Self.url(1), kind: .url))
        c.model.engine = .mpv // No native core; inject the decoder samples below.
        c.model.phase = .playing
        c.model.duration = 100
        c.model.capabilities.canSeek = true
        c.model.position = 99.5
        c.play()
        c.sampleVodPlayback()
        let notice = try #require(p.backend.pendingSkipUndo)
        c.model.phase = .ended
        c.model.position = 100
        _ = c.applyVodSkip(.releaseEnd)
        #expect(p.backend.undoSkip(notice.id))
        #expect(p.backend.pendingSkipUndo == nil)
        _ = c.applyVodSkip(.releaseEnd) // Duplicate EOF before the seek task runs.
        for _ in 0..<50 { await Task.yield() }
        c.model.phase = .playing
        c.sampleVodPlayback() // Decoder still reports the old end position.
        c.model.phase = .ended
        _ = c.applyVodSkip(.releaseEnd)
        for _ in 0..<20 { await Task.yield() }
        #expect(finished == 0)
        if untilFrame {
            c.model.phase = .playing
            c.model.position = notice.from
            c.sampleVodPlayback()
            #expect(p.backend.pendingSkipUndo == nil)
            c.model.phase = .ended
            _ = c.applyVodSkip(.releaseEnd) // Genuine EOF after the restored frame.
        } else {
            await p.advance(6) // Too little runtime for another playing frame.
        }
        _ = await wait { finished != 0 }
        #expect(finished == 1)
        await p.advance(6)
        #expect(finished == 1)
        await c.shutdown()
    }

    @Test func privateHistoryAndMemoryOnlySessionsAreNotDiskBacked() throws {
        var history = true
        let scratch = try ArtworkTestSupport.scratchFolder("vod-history")
        defer { try? FileManager.default.removeItem(at: scratch) } // Includes SQLite's WAL and SHM files.
        let location = scratch.appendingPathComponent("fixture.sqlite")
        let b = VodPlaybackBackend(databaseURL: location, enabled: { _ in true }, historyAllowed: { history })
        #expect(b.profiles.isPersistent)
        history = false
        #expect(!b.profiles.isPersistent)
        try b.profiles.setRate(1.25, for: "series")
        #expect(try b.profiles.rate(for: "series") == 1.25)
        #expect(!FileManager.default.fileExists(atPath: location.path))
        history = true
        #expect(b.profiles.isPersistent)
        try b.profiles.setRate(1.5, for: "series")
        #expect(FileManager.default.fileExists(atPath: location.path))
        let reopened = VodPlaybackProfiles(databaseURL: location, enabled: { _ in true })
        #expect(try reopened.rate(for: "series") == 1.5)
        history = false
        #expect(try b.profiles.rate(for: "series") == 1.25)
        #expect(!VodPlaybackProfiles(databaseURL: nil).isPersistent)
    }

    @Test func detailedImportDistinguishesRateOnlyChangedAndUnchangedRows() throws {
        let src = VodPlaybackProfiles(databaseURL: nil, enabled: { _ in true })
        let dst = VodPlaybackProfiles(databaseURL: nil, enabled: { _ in true })
        for key in ["a", "b", "c"] { try src.setMarkers(.init(introEnd: 4), for: key) }
        let bytes = try src.exportSkipPoints()
        try dst.setRate(1.5, for: "a")
        try dst.setMarkers(.init(introEnd: 2), for: "b")
        try dst.setMarkers(.init(introEnd: 4), for: "c")
        let report = try dst.importSkipPointsReporting(bytes)
        #expect(report.imported == 1 && report.replaced == 1)
        #expect(report.skipped == [.init(index: 2, reason: .unchanged)])
        #expect(try dst.rate(for: "a") == 1.5)
        let revision = dst.revision
        #expect(try dst.importSkipPoints(bytes) == 3)
        #expect(dst.revision == revision)
        #expect(throws: VodPlayerError.disabled) { try VodPlaybackProfiles(databaseURL: nil).importSkipPointsReporting(bytes) }
    }

    @Test func dormantMidrollSurvivesAndAnInvalidMergedRecordRollsBackAllWrites() throws {
        var middle = true
        let dst = VodPlaybackProfiles(databaseURL: nil, enabled: { middle || $0 != .midrollSkips })
        let old = VodSkipPoints(introEnd: 1, middle: [.init(start: 3, end: 6)])
        try dst.setMarkers(old, for: "b")
        middle = false
        let src = VodPlaybackProfiles(databaseURL: nil, enabled: { _ in true })
        try src.setMarkers(.init(introEnd: 2), for: "a")
        try src.setMarkers(.init(introEnd: 4), for: "b")
        let invalid = try src.exportSkipPoints()
        #expect(throws: VodPlayerError.invalidMarkers) { try dst.importSkipPointsReporting(invalid) }
        #expect(try dst.markers(for: "a") == .init())
        try src.setMarkers(.init(introEnd: 1), for: "b")
        let report = try dst.importSkipPointsReporting(src.exportSkipPoints())
        #expect(report.imported == 1 && report.replaced == 0)
        #expect(report.skipped == [.init(index: 1, reason: .unchanged)])
        middle = true
        #expect(try dst.markers(for: "b") == old)
    }

    @Test func animeSelectionAndRendererClearsAreReportedExactlyOnce() async throws {
        let p = Player()
        let b = p.backend, r = p.rig
        let url = Self.url(1)
        r.host.media?.sourceURL = url
        await r.controller.fileDidOpen()
        b.validateAnime = { r.controller.vodSelectionError($0, for: $1) }
        b.applyAnime = { r.controller.selectVodChain($0, for: $1) }
        r.controller.onVodChainCleared = { [weak b] in b?.didClearAnime(for: $0) }
        try b.selectAnime4K(.a, for: url)
        try b.selectAnime4K(.a, for: url)
        #expect(b.selectedAnime4K == .a)
        try b.selectAnime4K(.b, for: url)
        b.didClearAnime(for: Self.url(2))
        #expect(b.selectedAnime4K == .b)
        try b.selectAnime4K(nil, for: url)
        b.reset()
        #expect(p.events == [.animeSelection(.a), .animeSelection(.b), .animeSelection(nil)])
        try b.selectAnime4K(.b, for: url)
        r.host.media?.sourceURL = Self.url(2)
        await r.controller.fileDidOpen()
        #expect(b.selectedAnime4K == nil && p.events.last == .animeSelection(nil))
        try b.selectAnime4K(.a, for: Self.url(2))
        r.host.supportsEffects = false
        r.host.playbackHandler?()
        #expect(b.selectedAnime4K == nil && p.events.count == 7)
        await r.controller.waitForIdle()
    }

    @Test func animeFailuresDistinguishSourceRendererModeAndDisabledFeature() async throws {
        let p = Player()
        let b = p.backend, r = p.rig
        let url = Self.url(1)
        r.host.media?.sourceURL = url
        #expect(throws: VodPlayerError.effectsUnavailable) { try b.selectAnime4K(.a, for: url) }
        b.validateAnime = { r.controller.vodSelectionError($0, for: $1) }
        b.applyAnime = { r.controller.selectVodChain($0, for: $1) }
        r.controller.onVodChainCleared = { [weak b] in b?.didClearAnime(for: $0) }
        #expect(throws: VodPlayerError.notVodPlayback) { try b.selectAnime4K(.b, for: Self.url(2)) }
        r.host.media?.isAudioOnly = true
        #expect(throws: VodPlayerError.effectsUnavailable) { try b.selectAnime4K(.b, for: url) }
        r.host.media?.isAudioOnly = false
        try b.selectAnime4K(.a, for: url)
        var settings = try #require(r.controller.settings)
        settings.mode = .off
        r.controller.apply(settings: settings)
        #expect(b.selectedAnime4K == nil && p.events.last == .animeSelection(nil))
        for mode in [PictureEffectMode.off, .custom] {
            settings.mode = mode
            r.controller.apply(settings: settings)
            #expect(throws: VodPlayerError.incompatiblePictureMode) { try b.selectAnime4K(.a, for: url) }
            try b.selectAnime4K(nil, for: url)
        }
        settings.mode = .smart
        r.controller.apply(settings: settings)
        try b.selectAnime4K(.a, for: url)
        p.enabled.remove(.anime4K)
        p.sample(0)
        #expect(b.selectedAnime4K == nil && p.events.last == .animeSelection(nil))
        #expect(throws: VodPlayerError.disabled) { try b.selectAnime4K(.a, for: url) }
        await r.controller.waitForIdle()
    }
}
