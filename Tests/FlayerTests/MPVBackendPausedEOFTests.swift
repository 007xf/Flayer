import CFlayerMPV
import Foundation
import Testing
@testable import Flayer

extension MPVBackend {
    // Replay only the two libmpv boundary calls. The normal event loop owns and frees this name,
    // updates the real cache, and publishes through the same streams as the native pump.
    func replayEndProperty(_ key: String?, paused: Bool, eof: Bool) {
        var remaining = key
        pollEvents(next: { _ in
            var event = flayer_mpv_event()
            if let name = remaining {
                remaining = nil
                event.event_id = 22
                event.property_name = strdup(name)
            }
            return event
        }, readObserved: { name in
            switch name {
            case "pause": return .flag(paused)
            case "eof-reached": return .flag(eof)
            default: return (try? self.propertyJSON(name)) ?? .null
            }
        })
    }

    // One actor turn: the real wakeup from play() cannot interleave with the recorded keep-open
    // notification. No test sets the backend's state or the observed property dictionary.
    fileprivate func replayEndWhilePaused() throws {
        #expect(playbackSnapshot().state == .paused)
        replayEndProperty("eof-reached", paused: true, eof: false) // read at restart
        replayEndProperty(nil, paused: true, eof: true)           // EOF, but no EOF notification
        #expect(playbackSnapshot().state == .paused)
        try play()
        #expect(playbackSnapshot().state == .playing)
        replayEndProperty("pause", paused: true, eof: true)      // keep-open paused again
        #expect(playbackSnapshot().state == .ended, "Keep-open paused at EOF must finish even without an EOF notification")
    }
}

@Suite("MPV backend paused EOF notification")
struct MPVBackendPausedEOFTests {
    @Test func eofReachedWhilePausedThenPlayFinishes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("时轨之门.wav")
        // A real, paused local item supplies valid state to play(); only observer timing is replayed.
        try Data(SurroundFixtures.wav(channels: 1, rate: 8_000, data: .init(repeating: 0, count: 64_000))).write(to: url)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 16, frameHeight: 16))
        do {
            try await backend.load(url: url, autoplay: false)
            try await backend.waitUntilReady()
            try await backend.replayEndWhilePaused()
            await backend.close()
        } catch { await backend.close(); throw error }
    }
}
