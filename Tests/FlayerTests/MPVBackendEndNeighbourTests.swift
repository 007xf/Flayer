import CFlayerMPV
import Foundation
import Testing
@testable import Flayer

@Suite("MPV keep-open end neighbours", .serialized)
struct MPVBackendEndNeighbourTests {
    // A silent, seekable local item. Start halfway through it: pausing there is not EOF.
    private func withPausedItem(_ body: (MPVBackend, URL) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("mpv-end")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("时轨之门.wav")
        try Data(SurroundFixtures.wav(channels: 1, rate: 8_000,
                                     data: Array(repeating: 0, count: 16_000 * 30))).write(to: file)
        let core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 16, frameHeight: 16))
        do {
            try await core.load(url: file, autoplay: false, startPosition: 15)
            try await core.waitUntilReady()
            try await body(core, file)
            if await core.playbackSnapshot().state != .closed { await core.close() }
        } catch { await core.close(); throw error }
    }

    @Test func userPauseAtMiddleAndAtEndAndRepeatedSignalsPublishOneEnd() async throws {
        try await withPausedItem { core, _ in
            let (events, generation) = try await core.exerciseEndAndCloseStream()
            var edges: [MPVPlaybackSnapshot.State] = []
            var reports = 0
            for await event in events {
                guard case .snapshot(let snap) = event, snap.generation == generation else { continue }
                if snap.state == .ended { reports += 1 }
                if edges.last != snap.state { edges.append(snap.state) }
            }
            #expect(edges == [.paused, .playing, .paused, .playing, .ended])
            #expect(reports == 1, "A second pause or EOF notification is not a second completion")
        }
    }

    @Test(arguments: [MPVPlaybackSnapshot.State.ended, .paused, .playing])
    func seekBackKeepsThePauseIntent(_ before: MPVPlaybackSnapshot.State) async throws {
        try await withPausedItem { core, _ in try await core.exerciseSeekBack(from: before) }
    }

    @Test func previousFilesEndCannotCompleteTheLoadingOrFailedReplacement() async throws {
        try await withPausedItem { core, file in
            let previous = await core.markObserverEnd()
            let oldEntry = Int64(try #require(try await core.propertyDouble("playlist/0/id")))
            let missing = file.deletingLastPathComponent().appendingPathComponent("晴空物语.wav")
            let (samples, writer) = AsyncStream<[MPVPlaybackSnapshot]>.makeStream()
            await core.setCommandObserver { [weak core] args in
                guard args.first == "loadfile", args.dropFirst().first == missing.path, let core else { return }
                // command() calls this inline on MPVBackend after load installs its new source
                // and generation, but before the native file can answer.
                core.assumeIsolated { backend in
                    let before = backend.playbackSnapshot()
                    backend.replayRetiredEnd(oldEntry)
                    let afterOldEntry = backend.playbackSnapshot()
                    backend.replayEndProperty("pause", paused: true, eof: true)
                    _ = writer.yield([before, afterOldEntry, backend.playbackSnapshot()])
                }
            }
            do {
                try await core.load(url: missing, autoplay: false)
                try await core.waitUntilReady()
                Issue.record("The missing local file unexpectedly loaded")
            } catch MPVBackendError.operation { /* The native absent-file error is the fixture. */ }
            await core.setCommandObserver(nil)
            writer.finish()
            var intercepted: [[MPVPlaybackSnapshot]] = []
            for await pair in samples { intercepted.append(pair) }
            try #require(intercepted.count == 1)
            let states = intercepted[0]
            #expect(states.map(\.state) == [.loading, .loading, .loading])
            #expect(states[0].generation > previous && states.allSatisfy { $0.generation == states[0].generation })
            let failed = await core.playbackSnapshot()
            try #require(failed.state == .failed)
            try #require(failed.error != nil)
            await core.replayEndProperty("pause", paused: true, eof: true)
            let after = await core.playbackSnapshot()
            #expect(after.state == .failed && after.error == failed.error)
            #expect(after.generation == states[0].generation)
        }
    }

    @Test func observedEndLeavesNativePreloadedEntryForExplicitAdoption() async throws {
        try await withPausedItem { core, first in
            let next = first.deletingLastPathComponent().appendingPathComponent("星环战记.wav")
            try FileManager.default.copyItem(at: first, to: next)
            try #require(try await core.setPreload(next))
            let oldEntry = Int64(try #require(try await core.propertyDouble("playlist/0/id")))
            let entry = try #require(try await core.propertyDouble("playlist/1/id"))
            let previous = await core.markObserverEnd()
            #expect(await core.isPreloaded(next))
            #expect(try await core.propertyString("path") == first.path)

            let generation = try await core.load(url: next, autoplay: false)
            try await core.waitUntilReady()
            await core.replayRetiredEnd(oldEntry)
            let loaded = await core.playbackSnapshot()
            #expect(generation > previous && loaded.generation == generation)
            #expect(loaded.state == .paused)
            #expect(try await core.propertyString("path") == next.path)
            let position = try #require(try await core.propertyDouble("playlist-pos"))
            let selected = try await core.propertyDouble("playlist/\(Int(position))/id")
            #expect(selected == entry, "The selected entry must be the one that was appended, not a replacement")
        }
    }
}

private extension MPVBackend {
    // END_FILE carries the old native playlist entry ID; PROPERTY_CHANGE carries only a name.
    func replayRetiredEnd(_ entry: Int64) {
        var pending = true
        pollEvents(next: { _ in
            var event = flayer_mpv_event()
            if pending {
                pending = false
                event.event_id = 7; event.end_reason = 0; event.playlist_entry_id = entry
            }
            return event
        }, readObserved: { (try? self.propertyJSON($0)) ?? .null })
    }

    func markObserverEnd() -> UInt64 {
        replayEndProperty("eof-reached", paused: true, eof: true)
        let snapshot = playbackSnapshot()
        #expect(snapshot.state == .ended)
        return snapshot.generation
    }

    // Keep the ordering atomic with respect to real wakeups from play()/pause(). Close in
    // the same actor turn: the captured event stream is finite, with no sleeps or wall clock.
    func exerciseEndAndCloseStream() throws -> (AsyncStream<MPVBackendEvent>, UInt64) {
        let generation = playbackSnapshot().generation
        let updates = events()
        try play()
        replayEndProperty("pause", paused: false, eof: false)
        try pause()
        replayEndProperty("pause", paused: true, eof: false)
        #expect(playbackSnapshot().state == .paused)
        try play()
        replayEndProperty("pause", paused: false, eof: false)
        try pause()
        replayEndProperty("pause", paused: true, eof: true)
        #expect(playbackSnapshot().state == .ended, "EOF already true at the user's last-moment pause")
        replayEndProperty("pause", paused: true, eof: true)
        replayEndProperty("eof-reached", paused: true, eof: true)
        try play()
        replayEndProperty("pause", paused: true, eof: true)
        #expect(playbackSnapshot().state == .ended, "Direct play on a finished file settles at the first keep-open pause")
        close()
        return (updates, generation)
    }

    func exerciseSeekBack(from before: MPVPlaybackSnapshot.State) async throws {
        let paused = before != .playing
        if paused { try pause() } else { try play() }
        replayEndProperty("pause", paused: paused, eof: false)
        if before == .ended { _ = markObserverEnd() }
        let start = playbackSnapshot()
        #expect(start.state == before)
        try await seek(to: 2)
        // A seek/restart advertises the new non-EOF value. Exercise pause-first delivery as well.
        replayEndProperty("pause", paused: paused, eof: false)
        replayEndProperty("eof-reached", paused: paused, eof: false)
        let result = playbackSnapshot()
        #expect(result.state == (paused ? .paused : .playing))
        #expect(result.generation == start.generation)
    }
}
