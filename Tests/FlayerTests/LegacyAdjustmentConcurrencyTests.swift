import AppKit
import Testing
@testable import Flayer

@Suite("Rapid legacy adjustments retain the latest actual native state", .serialized)
@MainActor struct LegacyAdjustmentConcurrencyTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"))
    func mergedLegacyDeinterlaceIntentOverridesExplicitAdvancedModeAndPreservesUnrelatedMode() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-deinterlace-intent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "flayer.system.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), movie = dir.appendingPathComponent("sample.mp4")
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=s=160x120:r=10:d=4","-c:v","libx264",movie.path])
        #expect(generated.status == 0)
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults), library: library, commandDefaults: defaults)
        var errors: [String] = []
        let listener = Task { for await event in c.events { if case .error(let error) = event { errors.append(error.message) } } }
        defer { listener.cancel() }
        do {
            try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            // Both setters run in the same actor turn. The first transaction
            // must be superseded without losing its deinterlace intention.
            for (advanced, enabled, brightness, expected) in [(AdvancedDeinterlaceMode.off, true, 3.0, "yes"), (.on, false, 4.0, "no")] {
                try await c.advancedMedia.applyDeinterlace(advanced)
                var first = c.currentVideoAdjustments; first.deinterlace = enabled
                c.setVideoAdjustments(first)
                var merged = c.currentVideoAdjustments; merged.brightness = brightness
                c.setVideoAdjustments(merged)
                try await wait { !c.hasPendingLegacyAdjustments }
                let actualDeinterlace = try await core.propertyString("deinterlace")
                let actualBrightness = try await core.propertyDouble("brightness")
                #expect(actualDeinterlace == expected)
                #expect(actualBrightness == brightness)
                #expect(c.currentVideoAdjustments.deinterlace == enabled)
                #expect(c.advancedMedia.deinterlace == (enabled ? .on : .off))
            }
            // An unrelated legacy edit must keep an explicitly configured
            // advanced mode, rather than blindly forcing the legacy default.
            try await c.advancedMedia.applyDeinterlace(.automatic)
            var unrelated = c.currentVideoAdjustments; unrelated.brightness = 5
            c.setVideoAdjustments(unrelated)
            try await wait { !c.hasPendingLegacyAdjustments }
            let unrelatedNativeMode = try await core.propertyString("deinterlace")
            #expect(unrelatedNativeMode == "auto")
            #expect(c.advancedMedia.deinterlace == .automatic)
            // Returning to the applied boolean in one actor turn is still an
            // explicit off request; it must not resurrect advanced auto mode.
            var on = c.currentVideoAdjustments; on.deinterlace = true
            c.setVideoAdjustments(on)
            var off = c.currentVideoAdjustments; off.deinterlace = false
            c.setVideoAdjustments(off)
            var finalMerged = c.currentVideoAdjustments; finalMerged.brightness = 6
            c.setVideoAdjustments(finalMerged)
            try await wait { !c.hasPendingLegacyAdjustments }
            let finalNativeMode = try await core.propertyString("deinterlace")
            #expect(finalNativeMode == "no")
            #expect(!c.currentVideoAdjustments.deinterlace && c.advancedMedia.deinterlace == .off)
            // Once the legacy operation settles, a newly configured advanced
            // baseline must survive a later unrelated legacy adjustment.
            try await c.advancedMedia.applyDeinterlace(.automatic)
            var afterAdvancedChange = c.currentVideoAdjustments; afterAdvancedChange.brightness = 7
            c.setVideoAdjustments(afterAdvancedChange)
            try await wait { !c.hasPendingLegacyAdjustments }
            let newAdvancedBaseline = try await core.propertyString("deinterlace")
            #expect(newAdvancedBaseline == "auto" && c.advancedMedia.deinterlace == .automatic)
            #expect(errors.isEmpty, "Unexpected native errors: \(errors)")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"))
    func fiftyQueuedVideoAndAudioChangesAndImmediateTogglesDoNotLoseIntent() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-rapid-adjustments-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), movie = dir.appendingPathComponent("sample.mp4")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=s=160x120:r=10:d=4","-f","lavfi","-i","sine=duration=4","-c:v","libx264","-c:a","aac",movie.path]).status == 0)
        let c = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")), library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
        let window = NSWindow(contentRect: .init(x: 80,y: 80,width: 320,height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = c.videoView; window.orderFront(nil)
        defer { window.orderOut(nil) }
        var errors: [String] = []
        let listener = Task { for await event in c.events { if case .error(let e) = event { errors.append(e.message) } } }
        defer { listener.cancel() }
        do {
            try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv), runtime = try #require(c.commandRuntime)
            let imageRotate = try #require(runtime.catalog.records.first { $0.action?.name == "video.imageFilter" && $0.action?.parameter == "rotate" })
            #expect(runtime.state(of: .init(rawValue: imageRotate.id))?.isEnabled == true)
            #expect(runtime.perform(.init(rawValue: imageRotate.id)))
            #expect(runtime.perform(.init(rawValue: imageRotate.id)))
            try await wait {
                let rotation = try await core.propertyDouble("video-rotate")
                return !c.hasPendingLegacyAdjustments && rotation == 0
            }
            #expect(c.currentVideoAdjustments.rotationDegrees == 0)
            for i in 0..<50 {
                var video = c.currentVideoAdjustments
                video.brightness = Double(i); video.rotationDegrees = (i % 4) * 90
                c.setVideoAdjustments(video)
                var audio = c.currentAudioSettings
                audio.equalizerEnabled = i % 2 == 0; audio.preservePitch = i % 2 != 0
                c.setAudioSettings(audio)
            }
            try await wait {
                let brightness = try await core.propertyDouble("brightness")
                let rotation = try await core.propertyDouble("video-rotate")
                let pitch = try await core.propertyString("audio-pitch-correction")
                return !c.hasPendingLegacyAdjustments && brightness == 49 && rotation == 90 && pitch == "yes"
            }
            let audioFilters = try await core.propertyString("af")
            #expect(audioFilters?.isEmpty == true)
            #expect(c.currentVideoAdjustments.brightness == 49 && c.currentVideoAdjustments.rotationDegrees == 90)
            #expect(!c.currentAudioSettings.equalizerEnabled && c.currentAudioSettings.preservePitch)
            #expect(errors.isEmpty, "Unexpected native errors: \(errors)")
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    private func wait(_ predicate: () async throws -> Bool) async throws {
        for _ in 0..<500 { if try await predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }
}
