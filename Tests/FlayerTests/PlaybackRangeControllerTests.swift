import Foundation
import Testing
@testable import Flayer

@Suite("Persistent playback skip ranges and AB presets", .serialized)
@MainActor
struct PlaybackRangeControllerTests {
    @Test func changingHistoryDetachesExistingRangeServicesWithoutPersistingPrivateEdits() async throws {
        let f = try await fixture(); let c = f.controller
        defer { try? FileManager.default.removeItem(at: f.folder) }
        do {
            let file = f.folder.appendingPathComponent("durable/ranges.json")
            let fresh = PlaybackRangeController(owner: c, storageURL: file)
            #expect(fresh.revision == 0)
            fresh.setStorageURL(file)
            #expect(fresh.revision == 0)
            c.configuration.playbackRangeStorageURL = file
            c.configuration.persistHistory = true
            try await c.open(.init(source: .url(f.movie), autoplay: false))
            let heldReference = c.playbackRanges
            let saved = PlaybackRangeSettings(enabled: true, introSeconds: 0.25)
            try heldReference.updateSettings(saved)
            let before = try Data(contentsOf: file), beforeOffRevision = heldReference.revision
            c.configuration.persistHistory = false
            #expect(heldReference.revision == beforeOffRevision + 1)
            #expect(!heldReference.settings().enabled)
            try heldReference.updateSettings(.init(enabled: true, introSeconds: 0.75))
            try heldReference.saveABPreset(.init(title: "private", start: 0.25, end: 1))
            #expect(try Data(contentsOf: file) == before)
            #expect(heldReference.presets().count == 1)
            let beforeOnRevision = heldReference.revision
            c.configuration.persistHistory = true
            #expect(heldReference.revision == beforeOnRevision + 1)
            #expect(c.playbackRanges === heldReference)
            #expect(heldReference.settings() == saved && heldReference.presets().isEmpty)
            #expect(try Data(contentsOf: file) == before)
        } catch { await c.shutdown(); f.library.close(); throw error }
        await c.shutdown(); f.library.close()
    }

    @Test func togglingHistoryStopsAndReregistersNowPlayingWithoutTouchingSystemCenter() async throws {
        final class Sink: PlaybackNowPlayingRegistration {
            var stops = 0
            func stop() { stops += 1 }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-NowPlaying-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("test.sqlite"))
        var sinks: [Sink] = []
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: true, persistHistory: false, playbackRangeStorageURL: nil),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), persistHistory: false),
            library: library, installsCommandRuntime: false, makeNowPlaying: { _ in let s = Sink(); sinks.append(s); return s })
        #expect(sinks.isEmpty)
        c.configuration.persistHistory = true
        c.configuration.persistHistory = true
        #expect(sinks.count == 1)
        c.configuration.persistHistory = false
        #expect(sinks.map(\.stops) == [1])
        c.configuration.persistHistory = true
        c.configuration.audioEnabled = false
        #expect(sinks.map(\.stops) == [1, 1])
        await c.shutdown()
        c.configuration.audioEnabled = true
        #expect(sinks.count == 2)
        library.close()
    }

    @Test func strictIntervalsRejectOverlapAndMergeTouchingRangesForOneSeek() throws {
        let adjacent = PlaybackRangeSettings(enabled:true,introSeconds:0.5,ranges:[.init(start:0.5,end:1),.init(start:2,end:2.5)])
        #expect(try PlaybackRangeController.targetToSkip(position:0.1,duration:4,settings:adjacent) == 1)
        #expect(try PlaybackRangeController.targetToSkip(position:1,duration:4,settings:adjacent) == nil)
        #expect(try PlaybackRangeController.targetToSkip(position:2.1,duration:4,settings:adjacent) == 2.5)
        #expect(try PlaybackRangeController.targetToSkip(position:3.6,duration:4,settings:.init(enabled:true,outroSeconds:0.5)) == 4)
        #expect(try PlaybackRangeController.targetToSkip(position:3.6,duration:nil,settings:.init(enabled:true,outroSeconds:0.5)) == nil)
        for invalid in [PlaybackRangeSettings(enabled:true,introSeconds:.nan), .init(enabled:true,ranges:[.init(start:2,end:1)]),
                        .init(enabled:true,ranges:[.init(start:1,end:2),.init(start:1.5,end:2.5)]),
                        .init(enabled:true,introSeconds:2,ranges:[.init(start:1,end:3)]),
                        .init(enabled:true,introSeconds:2,outroSeconds:2), .init(enabled:true,ranges:[.init(start:1,end:5)])] {
            #expect(throws:FlayerError.self) { try PlaybackRangeController.validate(invalid,duration:4) }
        }
        #expect(try PlaybackRangeController.targetToSkip(position:0.2,duration:4,settings:.init()) == nil)
    }

    @Test func rulesPersistPrivatelyAndFileMetadataChangeDoesNotApplyOldPresets() async throws {
        let context = try await fixture(); let c = context.controller
        defer { try? FileManager.default.removeItem(at:context.folder) }
        do {
            try await c.open(.init(source:.url(context.movie),autoplay:false))
            let storage = context.folder.appendingPathComponent("private/01 rules.json")
            let ranges = PlaybackRangeController(owner:c,storageURL:storage)
            #expect(!ranges.settings().enabled && ranges.presets().isEmpty)
            let settings = PlaybackRangeSettings(enabled:true,introSeconds:0.4,outroSeconds:0.3,ranges:[.init(start:1,end:1.4)])
            let preset = PlaybackABPreset(title:"First scene",start:0.5,end:1.5)
            try ranges.updateSettings(settings); try ranges.saveABPreset(preset)
            let restored = PlaybackRangeController(owner:c,storageURL:storage)
            #expect(restored.settings() == settings && restored.presets() == [preset])
            let bytes = try String(contentsOf:storage,encoding:.utf8)
            #expect(!bytes.contains(context.movie.path) && !bytes.contains(context.movie.absoluteString))
            #expect(!bytes.contains("Cookie") && !bytes.contains("headers"))
            let fileAttributes = try FileManager.default.attributesOfItem(atPath:storage.path)
            let parentAttributes = try FileManager.default.attributesOfItem(atPath:storage.deletingLastPathComponent().path)
            #expect((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            #expect((parentAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
            let original = try Data(contentsOf:context.movie)
            let oldDate = (try FileManager.default.attributesOfItem(atPath:context.movie.path)[.modificationDate] as? Date) ?? Date()
            try FileManager.default.setAttributes([.modificationDate:oldDate.addingTimeInterval(0.25)],ofItemAtPath:context.movie.path)
            try await c.open(.init(source:.url(context.movie),autoplay:false))
            #expect(!restored.settings().enabled && restored.status == .sourceChanged)
            #expect(restored.presets().isEmpty)
            #expect(try String(contentsOf:storage,encoding:.utf8) == bytes, "A changed file must not delete the old version's saved presets")
            #expect(try Data(contentsOf:context.movie) == original)
            await c.shutdown(); context.library.close()
        } catch { await c.shutdown(); context.library.close(); throw error }
    }

    @Test func pausedLiveAndUnseekableMediaDoNotSkipAndRepeatedUpdatesOnlySeekOnce() async throws {
        let context = try await fixture(); let c = context.controller
        defer { try? FileManager.default.removeItem(at:context.folder) }
        do {
            try await c.open(.init(source:.url(context.movie),autoplay:false))
            let ranges = PlaybackRangeController(owner:c,storageURL:nil)
            try ranges.updateSettings(.init(enabled:true,introSeconds:0.6))
            #expect(ranges.onPlaybackUpdate() == nil)
            c.model.phase = .playing; c.model.capabilities.canSeek = false
            #expect(ranges.onPlaybackUpdate() == nil)
            c.model.capabilities.canSeek = true; c.model.media?.isLive = true
            #expect(ranges.onPlaybackUpdate() == nil)
            c.model.media?.isLive = false
            #expect(ranges.onPlaybackUpdate() == 0.6)
            for _ in 0..<40 { #expect(ranges.onPlaybackUpdate() == nil) }
            #expect(ranges.automaticSeekCount == 1)
            try await wait { c.model.position >= 0.55 }
            #expect(ranges.automaticSeekCount == 1)
            let memoryOnly = PlaybackRangeController(owner:c,storageURL:nil)
            #expect(!memoryOnly.settings().enabled, "nil storage must not share a process-global or disk cache")
            await c.shutdown(); context.library.close()
        } catch { await c.shutdown(); context.library.close(); throw error }
    }

    @Test func batchPresetValidationIsAtomicAndSeparateWritersPreserveOtherFields() async throws {
        let context = try await fixture(); let c = context.controller
        defer { try? FileManager.default.removeItem(at:context.folder) }
        do {
            try await c.open(.init(source:.url(context.movie),autoplay:false))
            let file = context.folder.appendingPathComponent("private/01 rules.json")
            let first = PlaybackRangeController(owner:c,storageURL:file), second = PlaybackRangeController(owner:c,storageURL:file)
            let settings = PlaybackRangeSettings(enabled:true,introSeconds:0.5)
            try first.updateSettings(settings)
            let preset = PlaybackABPreset(title:"Scene",start:1,end:2)
            try second.replaceABPresets([preset])
            let restored = PlaybackRangeController(owner:c,storageURL:file)
            #expect(restored.settings() == settings && restored.presets() == [preset])
            let before = try Data(contentsOf:file)
            #expect(throws:FlayerError.self) { try restored.replaceABPresets([preset,preset]) }
            #expect(try Data(contentsOf:file) == before && restored.presets() == [preset])
            #expect(throws:FlayerError.self) { try restored.replaceABPresets([.init(title:"Invalid",start:3,end:1)]) }
            #expect(try Data(contentsOf:file) == before)
            try restored.replaceABPresets([])
            let empty = PlaybackRangeController(owner:c,storageURL:file)
            #expect(empty.presets().isEmpty && empty.settings() == settings)
            #expect(FileManager.default.fileExists(atPath:context.movie.path))
            await c.shutdown(); context.library.close()
        } catch { await c.shutdown(); context.library.close(); throw error }
    }

    @Test func realMPVSkipsIntroMiddleAndOutroAndSavedABPresetReachesNativeProperties() async throws {
        let context = try await fixture(); let c = context.controller
        defer { try? FileManager.default.removeItem(at:context.folder) }
        do {
            try await c.open(.init(source:.url(context.movie),autoplay:false))
            let ranges = PlaybackRangeController(owner:c,storageURL:nil)
            let preset = PlaybackABPreset(title:"Loop",start:0.5,end:1)
            try ranges.saveABPreset(preset)
            #expect(try await ranges.applyABPreset(preset.id) == .init(start:0.5,end:1))
            let core = try #require(c.mpv)
            #expect(try await core.propertyDouble("ab-loop-a") == 0.5)
            #expect(try await core.propertyDouble("ab-loop-b") == 1)
            try ranges.removeABPreset(preset.id); #expect(ranges.presets().isEmpty)
            #expect(FileManager.default.fileExists(atPath:context.movie.path))
            c.setABLoop(.init()); c.seek(.absolute(0))
            try await wait { c.model.abLoop.start == nil && c.model.position < 0.05 }
            try ranges.updateSettings(.init(enabled:true,introSeconds:0.6,outroSeconds:0.5,ranges:[.init(start:1.1,end:1.6)]))
            c.play()
            let ticker = Task { @MainActor in
                while !Task.isCancelled {
                    ranges.onPlaybackUpdate()
                    do { try await Task.sleep(nanoseconds:5_000_000) } catch { return }
                }
            }
            do {
                try await wait { ranges.automaticSeekCount == 3 && c.model.phase == .ended }
                ticker.cancel(); await ticker.value
            } catch { ticker.cancel(); await ticker.value; throw error }
            #expect(ranges.lastSkipTarget == 4)
            #expect((await core.playbackSnapshot()).state == .ended)
            if let result = ProcessInfo.processInfo.environment["FLAYER_RANGE_RESULT"] {
                let summary: [String:Any] = ["passed":true,"date":"2026-10-29","introTarget":0.6,"middleTarget":1.6,"outroTarget":4,
                    "automaticSeekCount":ranges.automaticSeekCount,"nativeEnded":true,"abPresetAppliedToNative":true,"sourceFilePreserved":true]
                try JSONSerialization.data(withJSONObject:summary,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:result),options:.atomic)
            }
            await c.shutdown(); context.library.close()
        } catch { await c.shutdown(); context.library.close(); throw error }
    }

    private func fixture() async throws -> (folder:URL,movie:URL,controller:PlaybackCoordinator,library:MediaLibrary) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ranges-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let movie = folder.appendingPathComponent("01 private identity source.mp4"), ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let result = try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","testsrc2=duration=4:size=160x120:rate=20","-c:v","libx264","-preset","ultrafast",movie.path])
        #expect(result.status == 0)
        let library = MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        let controller = PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,persistHistory:false),playlist:PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json")),library:library)
        return (folder,movie,controller,library)
    }
    private func wait(_ condition:()->Bool) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(nanoseconds:5_000_000) }
        throw MPVBackendError.timedOut
    }
}
