import AppKit
import Foundation
import Testing
@testable import Flayer

/// The ended card counts down before the next queue item and can be skipped or cancelled;
/// repeated HUD steps refresh one OSD instead of re-animating it.
@Suite("End-of-file countdown and OSD feedback", .serialized)
@MainActor struct FlayerAutoAdvanceTests {
    private func fixture() async throws -> (PlaybackCoordinator, URL, URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-advance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let first = folder.appendingPathComponent("01 first.wav"), second = folder.appendingPathComponent("02 second.wav")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=duration=0.6",first.path]).status == 0)
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=duration=3",second.path]).status == 0)
        var configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, persistHistory: false)
        configuration.autoAdvanceDelay = 0.8
        let c = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (c, folder, first, second)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<600 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }

    @Test func countdownAnnouncesTheNextItemThenAdvances() async throws {
        let (c, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await c.open(.init(source: .files([first, second]), autoplay: true, enginePreference: .mpv))
            try await wait { c.autoAdvance.isCounting }
            #expect(c.originalSource?.url == first, "Nothing advances while the countdown runs")
            #expect(c.playlist.currentIndex == 0)
            #expect(c.autoAdvance.nextTitle == "02 second")
            try await wait { c.originalSource?.url == second && c.model.phase == .playing }
            #expect(!c.autoAdvance.isCounting)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func cancellingTheCountdownStaysOnTheFinishedItem() async throws {
        let (c, folder, first, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await c.open(.init(source: .files([first, folder.appendingPathComponent("02 second.wav")]), autoplay: true, enginePreference: .mpv))
            try await wait { c.autoAdvance.isCounting }
            c.autoAdvance.cancel()
            try await Task.sleep(nanoseconds: 1_200_000_000)
            #expect(c.originalSource?.url == first && c.playlist.currentIndex == 0, "Cancel keeps the finished item and the queue position")
            #expect(c.model.phase == .ended)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func advanceNowSkipsTheRestOfTheCountdown() async throws {
        let (c, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A long countdown, so only advanceNow (not the countdown expiring) can explain an advance within a second.
        c.configuration.autoAdvanceDelay = 3
        do {
            try await c.open(.init(source: .files([first, second]), autoplay: true, enginePreference: .mpv))
            try await wait { c.autoAdvance.isCounting }
            let started = Date()
            c.autoAdvance.advanceNow()
            try await wait { c.originalSource?.url == second }
            #expect(Date().timeIntervalSince(started) < 1)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func pausingDuringTheCountdownEndsIt() async throws {
        let (c, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await c.open(.init(source: .files([first, second]), autoplay: true, enginePreference: .mpv))
            try await wait { c.autoAdvance.isCounting }
            c.pause()   // a headphone or remote pause while the ended card counts down
            #expect(!c.autoAdvance.isCounting, "The card must not keep counting toward an advance that pause has ruled out")
            try await Task.sleep(nanoseconds: 1_200_000_000)
            #expect(c.originalSource?.url == first && c.playlist.currentIndex == 0, "Still on the finished item, not \(second.lastPathComponent)")
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func repeatedHUDStepsUpdateOneOSD() {
        let ui = FlayerUIState()
        ui.showOSD("音量 50%", symbol: "speaker.wave.2.fill", level: 0.5)
        let first = try? #require(ui.osd?.id)
        ui.showOSD("音量 55%", symbol: "speaker.wave.2.fill", level: 0.55)
        #expect(ui.osd?.id == first && ui.osd?.text == "音量 55%")
        ui.showOSD("已暂停", symbol: "pause.fill")
        #expect(ui.osd?.id != first, "A different message animates in as new")
    }
}

@Suite("Live on-air duration text")
struct LiveElapsedTextTests {
    @Test func onAirDurationReadsInHoursAndMinutes() {
        #expect(FlayerFormat.liveElapsed(30) == "不到 1 分钟")
        #expect(FlayerFormat.liveElapsed(45 * 60) == "45 分钟")
        #expect(FlayerFormat.liveElapsed(2 * 3600 + 13 * 60 + 20) == "2 小时 13 分")
        #expect(FlayerFormat.liveElapsed(.nan) == "不到 1 分钟")
    }
}

/// The per-file sync policy resets delays for a new file. It must do so before the file
/// plays: a delay the user sets as soon as playback shows must survive the rest of open().
@Suite("New-file delay policy does not override the user", .serialized)
@MainActor struct NewFileDelayPolicyTests {
    @Test func delaySetAsPlaybackStartsSurvivesTheEndOfOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-delay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let media = folder.appendingPathComponent("clip.mp4")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=duration=4:size=160x120:rate=10","-c:v","libx264",media.path]).status == 0)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        do {
            #expect(c.commandRuntime?.mediaService?.preferences.keepSubtitleSync == false, "Default policy resets per file")
            for round in 0..<5 {
                let nativeBefore = await c.mpv?.playbackSnapshot().generation
                let opening = Task { try await c.open(.init(source: .url(media), autoplay: true, enginePreference: .mpv)) }
                // The previous round's file still plays until the new load replaces it: wait for the
                // engine to load the new file and for the model to report it playing.
                // stop() also advances the native generation, so require the engine itself to be
                // playing again: that only happens once the new file has loaded.
                func newFilePlaying() async -> Bool {
                    guard let snapshot = await c.mpv?.playbackSnapshot(), snapshot.generation != nativeBefore,
                          snapshot.state == .playing else { return false }
                    return c.model.phase == .playing
                }
                for _ in 0..<1000 { if await newFilePlaying() { break }; try await Task.sleep(nanoseconds: 1_000_000) }
                let wanted = 1.25 + Double(round)
                c.setSubtitleDelay(wanted)
                try await opening.value
                for _ in 0..<300 where c.model.subtitleDelay != wanted { try await Task.sleep(nanoseconds: 10_000_000) }
                try await Task.sleep(nanoseconds: 200_000_000)
                let native = try await c.mpv?.propertyDouble("sub-delay")
                #expect(native == wanted, "Round \(round): native \(String(describing: native)), model \(c.model.subtitleDelay), the policy must not reset a delay set during open")
            }
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }
}
