import AppKit
import Foundation
import ImageIO
import Testing
@testable import Flayer

/// T1/F acceptance: every parameter of an accepted action is exercised against
/// a real coordinator/core. UI-only and physical-output actions live elsewhere.
@Suite("Complete main command native acceptance", .serialized)
@MainActor struct CommandCatalogMainNativeTests {
    private static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled)) func ratesGeometryAndPictureAdjustmentsCoverEveryParameter() async throws {
        try await withMainFixture { f in
            let actions: Set<String> = ["setRate", "rotation", "rotateCycle", "videoDelta", "zoom", "zoomIn", "zoomOut", "zoomReset", "aspect", "aspectCycle", "videoReset"]
            let records = f.catalog.records.filter { $0.action.map { actions.contains($0.name) } == true }
            #expect(records.filter { $0.action?.name == "setRate" }.count == 13)
            for record in records {
                let action = try #require(record.action)
                var baseline = FlayerVideoAdjustments()
                baseline.brightness = 10; baseline.contrast = 11; baseline.saturation = 12; baseline.hue = 13
                baseline.rotationDegrees = 90; baseline.zoom = 1.25; baseline.aspectRatio = 1.6
                f.c.setVideoAdjustments(baseline); f.c.setRate(1.1)
                try await f.wait { f.c.currentVideoAdjustments == baseline && abs(f.c.model.rate - 1.1) < 0.001 }
                try f.run(record)
                switch action.name {
                case "setRate": try await f.expectDouble("speed", action.number!)
                case "rotation": try await f.expectDouble("video-rotate", action.number!)
                case "rotateCycle": try await f.expectDouble("video-rotate", 180)
                case "videoDelta":
                    let key = try #require(action.parameter)
                    let base = ["brightness":10.0,"contrast":11,"saturation":12,"hue":13][key]!
                    try await f.expectDouble(key, base + action.number!)
                case "zoom": try await f.expectDouble("video-zoom", log2(action.number!))
                case "zoomIn": try await f.expectDouble("video-zoom", log2(1.35))
                case "zoomOut": try await f.expectDouble("video-zoom", log2(1.15))
                case "zoomReset": try await f.expectDouble("video-zoom", 0)
                case "aspect": try await f.expectDouble("video-aspect-override", action.number ?? -1)
                case "aspectCycle": try await f.expectDouble("video-aspect-override", 1.85)
                case "videoReset":
                    for key in ["brightness","contrast","saturation","hue","video-rotate","video-zoom"] { try await f.expectDouble(key, 0) }
                    try await f.expectDouble("video-aspect-override", -1)
                default: Issue.record("Uncovered main parameter \(record.id)")
                }
            }
        }
    }

    @Test(.enabled(if: enabled)) func pictureAndAudioTogglesRestoreActualNativeValues() async throws {
        try await withMainFixture { f in
            var eq = FlayerAudioSettings(); eq.equalizerGains[0] = 3
            f.c.setAudioSettings(eq); try await f.wait { f.c.currentAudioSettings == eq }
            let toggles: [(String,String,String)] = [
                ("flipHorizontal","vf","hflip"), ("flipVertical","vf","vflip"),
                ("sharpenToggle","vf","unsharp"), ("denoiseToggle","vf","hqdn3d"),
                ("equalizerToggle","af","equalizer"), ("normalizeToggle","af","dynaudnorm")]
            for (action, property, fragment) in toggles {
                for record in f.records(action) {
                    try f.run(record); try await f.expectString(property) { $0.contains(fragment) }
                    try f.run(record); try await f.expectString(property) { !$0.contains(fragment) }
                }
            }
            for record in f.records("debandToggle") {
                try f.run(record); try await f.expectString("deband") { $0 == "yes" }
                // The toggle applies the standard deband set, not mpv's defaults (grain 32).
                for (key, value) in [("deband-iterations", 1.0), ("deband-threshold", 35.0), ("deband-range", 16.0), ("deband-grain", 5.0)] {
                    try await f.expectString(key) { Double($0) == value }   // mpv prints some of these as floats
                }
                try f.run(record); try await f.expectString("deband") { $0 == "no" }
            }
            for record in f.records("mute") {
                try f.run(record); try await f.expectString("mute") { $0 == "yes" }
                try f.run(record); try await f.expectString("mute") { $0 == "no" }
            }
            for record in f.records("preservePitch") {
                try f.run(record); try await f.expectString("audio-pitch-correction") { $0 == (record.action!.number == 0 ? "no" : "yes") }
            }
            for record in f.records("audioDefaultDevice") {
                let devices = try await f.core.propertySnapshot(["audio-device-list"])
                let device = try #require(devices.values["audio-device-list"]?.items.compactMap { $0["name"].text }.first { $0 != "auto" })
                var settings=f.c.currentAudioSettings; settings.outputDeviceUID=device
                f.c.setAudioSettings(settings); try await f.expectString("audio-device") { $0 == device }
                try f.run(record); try await f.expectString("audio-device") { $0 == "auto" }
                #expect(f.c.currentAudioSettings.outputDeviceUID == nil)
            }
            for record in f.records("advancedDeinterlace") {
                try await f.c.advancedMedia.applyDeinterlace(.off)
                let expected = record.action!.parameter == "cycle" ? "auto" : record.action!.parameter!
                try f.run(record); try await f.expectString("deinterlace") { $0 == expected }
                #expect(f.c.advancedMedia.deinterlace.rawValue == expected)
            }
            try await f.c.advancedMedia.applyDeinterlace(.off)
        }
    }

    @Test(.enabled(if: enabled)) func trackCyclingSubtitleVisibilityAndStyleReachNativeSelection() async throws {
        try await withMainFixture { f in
            for (action,kind,property) in [("cycleVideo",FlayerTrackKind.video,"vid"),("cycleAudio",.audio,"aid"),("cycleSubtitle",.subtitle,"sid")] {
                let tracks = f.c.model.tracks.filter { $0.id.kind == kind }
                #expect(tracks.count == 2)
                let original = try #require(f.c.model.selectedTracks[kind])
                let next = try #require(tracks.first { $0.id != original })
                for record in f.records(action) {
                    try f.run(record); try await f.expectString(property) { $0 == next.id.raw }
                    try await f.wait { f.c.model.selectedTracks[kind] == next.id }
                    try f.run(record); try await f.expectString(property) { $0 == original.raw }
                    try await f.wait { f.c.model.selectedTracks[kind] == original }
                }
            }
            for record in f.records("toggleSubtitles") {
                let original = try #require(f.c.model.selectedTracks[.subtitle])
                try f.run(record); try await f.expectString("sid") { $0 == "no" }
                try f.run(record); try await f.expectString("sid") { $0 == original.raw }
            }
            let off = try #require(f.records("subtitleOff").first)
            try f.run(off); try await f.expectString("sid") { $0 == "no" }
            f.c.select(track: f.c.model.tracks.first { $0.id.kind == .subtitle }?.id, kind: .subtitle)
            try await f.wait { f.c.model.selectedTracks[.subtitle] != nil }
            for action in ["subtitleLarger","subtitleSmaller","subtitleUp","subtitleDown","subtitlePositionReset"] {
                for record in f.records(action) {
                    var style = FlayerSubtitleStyle(); style.fontSize = 36; style.bottomMarginPercent = 8
                    f.c.setSubtitleStyle(style); try await f.wait { f.c.model.subtitleStyle == style }
                    try f.run(record)
                    let size = action == "subtitleLarger" ? 38.0 : action == "subtitleSmaller" ? 34 : 36
                    let margin = action == "subtitleUp" ? 9.0 : action == "subtitleDown" ? 7 : action == "subtitlePositionReset" ? 6 : 8
                    try await f.expectDouble("sub-font-size", size * 2 / 3)
                    try await f.expectDouble("sub-margin-y", (margin * 7.2).rounded())
                }
            }
        }
    }

    @Test(.enabled(if: enabled)) func abMarksMovesClearsAndChapterLoopReadNativeEndpoints() async throws {
        try await withMainFixture { f in
            try await f.seek(2)
            try f.runFirst("markA"); try await f.expectDouble("ab-loop-a", 2)
            try await f.seek(5)
            try f.runFirst("markB"); try await f.expectDouble("ab-loop-b", 5)
            for action in ["moveA","moveB","moveAB"] {
                for record in f.records(action) {
                    f.c.setABLoop(.init(start:2,end:5)); try await f.expectDouble("ab-loop-a", 2); try await f.expectDouble("ab-loop-b", 5)
                    try f.run(record)
                    let delta = record.action!.number!
                    try await f.expectDouble("ab-loop-a", action == "moveB" ? 2 : 2 + delta)
                    try await f.expectDouble("ab-loop-b", action == "moveA" ? 5 : 5 + delta)
                }
            }
            try f.runFirst("toggleAB"); try await f.expectString("ab-loop-a") { $0 == "no" }; try await f.expectString("ab-loop-b") { $0 == "no" }
            try f.runFirst("toggleAB"); try await f.expectDouble("ab-loop-a", 2.1); try await f.expectDouble("ab-loop-b", 5.1)
            try f.runFirst("clearA"); try await f.expectString("ab-loop-a") { $0 == "no" }; try await f.expectDouble("ab-loop-b", 5.1)
            f.c.setABLoop(.init(start:2,end:5)); try await f.expectDouble("ab-loop-a", 2)
            try f.runFirst("clearB"); try await f.expectDouble("ab-loop-a", 2); try await f.expectString("ab-loop-b") { $0 == "no" }
            try f.runFirst("clearAB"); try await f.expectString("ab-loop-a") { $0 == "no" }
            try await f.seek(7); try f.runFirst("chapterLoop")
            try await f.expectDouble("ab-loop-a", 6); try await f.expectDouble("ab-loop-b", try #require(f.c.model.duration))
            try f.runFirst("clearAB")
            try await f.expectString("ab-loop-a") { $0 == "no" }; try await f.expectString("ab-loop-b") { $0 == "no" }
            try await f.seek(3.5); try f.runFirst("addBookmark")
            #expect(f.c.model.bookmarks.contains { abs($0.time - 3.5) < 0.1 })
            #expect(f.library.bookmarks(for: f.movie).contains { abs($0.time - 3.5) < 0.1 })
            let skip = try #require(f.records("skipToggle").first)
            try f.run(skip); #expect(f.c.playbackRanges.settings().enabled)
            try f.run(skip); #expect(!f.c.playbackRanges.settings().enabled)
        }
    }

    @Test(.enabled(if: enabled)) func indexedNavigationFramesAndPlaybackControlsMoveActualDecoder() async throws {
        try await withMainFixture { f in
            try await f.seek(3.2); try f.runFirst("keyframePrevious"); try await f.waitPosition(3)
            try f.runFirst("keyframeNext"); try await f.waitPosition(4)
            try await f.seek(3.2); try f.runFirst("subtitlePrevious"); try await f.waitPosition(2)
            try f.runFirst("subtitleNext"); try await f.waitPosition(5)
            try await f.seek(5.7); try f.runFirst("subtitleCurrent"); try await f.waitPosition(5)
            try await f.seek(3)
            let frameBefore = (await f.core.playbackSnapshot()).position
            try f.runFirst("nextFrame"); try await f.wait { f.c.model.position > frameBefore + 0.02 }
            let after = (await f.core.playbackSnapshot()).position
            try f.runFirst("previousFrame"); try await f.wait { f.c.model.position < after - 0.02 }
            try f.runFirst("play"); try await f.wait { f.c.model.phase == .playing }; try await f.expectString("pause") { $0 == "no" }
            try f.runFirst("pause"); try await f.wait { f.c.model.phase == .paused }; try await f.expectString("pause") { $0 == "yes" }
            try f.runFirst("stop"); try await f.waitPosition(0); try await f.expectString("pause") { $0 == "yes" }
        }
    }

    @Test(.enabled(if: enabled)) func captureFormatsSnapshotsClipboardAndRecordingPublishRealFiles() async throws {
        let clipboard = try MainClipboardBackup()
        defer { clipboard.restore() }
        try await withMainFixture { f in
            let shots = f.folder.appendingPathComponent("screenshots")
            f.runtime.systemService?.setCaptureFolder(.image, shots)
            f.runtime.systemService?.update { $0.imageNameDateTime = false; $0.imageNamePlaybackTime = true }
            try await f.seek(2.2)
            for formatRecord in f.records("captureFormat") {
                try f.run(formatRecord)
                #expect(f.runtime.snapshotFormat.rawValue == formatRecord.action!.parameter)
                #expect(f.runtime.state(of: .init(rawValue: formatRecord.id))?.isChecked == true)
                for action in ["sourceSnapshot","screenSnapshot"] {
                    let before = f.runtime.systemService?.lastCapture
                    try f.runFirst(action)
                    try await f.wait { f.runtime.systemService?.lastCapture != before }
                    let file = try #require(f.runtime.systemService?.lastCapture)
                    #expect(file.deletingLastPathComponent().standardizedFileURL.path == shots.standardizedFileURL.path)
                    #expect(file.pathExtension == formatRecord.action!.parameter && file.lastPathComponent.contains("[00.00.02."))
                    let image = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
                    let expectedType=["png":"public.png","jpeg":"public.jpeg","bmp":"com.microsoft.bmp"][formatRecord.action!.parameter!]
                    #expect(CGImageSourceGetType(image) as String? == expectedType)
                    let decoded = try #require(CGImageSourceCreateImageAtIndex(image,0,nil))
                    #expect(decoded.width > 0 && decoded.height > 0)
                }
            }
            for action in ["copySourceSnapshot","copyScreenSnapshot"] {
                let before = NSPasteboard.general.changeCount
                try f.runFirst(action); try await f.wait { NSPasteboard.general.changeCount > before }
                #expect(NSImage(pasteboard: .general) != nil)
            }
            let saved = f.folder.appendingPathComponent("recorded.mp4")
            try await f.c.captureService.startRecording(.init(destination:saved))
            f.c.play(); try await f.wait { f.c.model.position > 2.7 }; f.c.pause()
            try f.runFirst("recordStop"); try await f.wait { f.c.captureService.state == .saved(saved) }
            let probe = try #require(BackendToolLocator.executable("ffprobe"))
            let result = try await BackendProcess.run(executable:probe,arguments:["-v","error","-show_entries","format=duration:stream=codec_type","-of","json",saved.path])
            #expect(result.status == 0)
            let object = try #require(try JSONSerialization.jsonObject(with:result.stdout) as? [String:Any])
            let streams = try #require(object["streams"] as? [[String:Any]])
            #expect(Set(streams.compactMap { $0["codec_type"] as? String }) == ["video","audio"])
            let cancelled = f.folder.appendingPathComponent("cancelled.mp4")
            try await f.c.captureService.startRecording(.init(destination:cancelled))
            try f.runFirst("recordCancel"); try await f.wait { f.c.captureService.state == .cancelled }
            #expect(!FileManager.default.fileExists(atPath:cancelled.path))
        }
    }

    @Test(.enabled(if: enabled)) func explicitEngineCommandsSwitchActualCoreAndAutomaticReopens() async throws {
        try await withMainFixture { f in
            try await f.c.open(.init(source:.url(f.avMovie),autoplay:false,enginePreference:.mpv))
            for record in f.records("switchEngine") {
                let engine = try #require(FlayerEngineKind(rawValue:record.action!.parameter!))
                let generation=f.c.generation
                try f.run(record); try await f.wait { !f.runtime.hasPendingCommands && f.c.generation > generation && f.c.model.engine == engine && f.c.model.media != nil && f.c.model.phase == .paused }
                if engine == .avfoundation { #expect(f.c.avEngine.player.currentItem?.status == .readyToPlay) }
                else { #expect((await f.core.playbackSnapshot()).tracks.contains { $0.kind == "video" }) }
            }
            f.c.configuration.defaultEngine = .avfoundation
            let before = f.c.generation
            try f.runFirst("engineAutomatic")
            try await f.wait { !f.runtime.hasPendingCommands && f.c.generation > before && f.c.configuration.defaultEngine == nil && f.c.model.engine == .mpv && f.c.model.media != nil }
        }
    }
}

@MainActor final class MainClipboardBackup {
    private let data: [[(NSPasteboard.PasteboardType,Data)]]
    init() throws {
        data = try (NSPasteboard.general.pasteboardItems ?? []).map { item in
            try item.types.map { type in
                guard let bytes = item.data(forType:type) else { throw MPVBackendError.invalidInput("Clipboard contains an unmaterialized promised type; cannot safely restore it") }
                return (type,bytes)
            }
        }
    }
    func restore() {
        let items = data.map { entries -> NSPasteboardItem in
            let item=NSPasteboardItem();for(type,bytes) in entries { item.setData(bytes,forType:type) };return item
        }
        NSPasteboard.general.clearContents()
        if !items.isEmpty { #expect(NSPasteboard.general.writeObjects(items)) }
        let restored = NSPasteboard.general.pasteboardItems ?? []
        #expect(restored.count == data.count)
        for (index, entries) in data.enumerated() where restored.indices.contains(index) {
            for(type,bytes) in entries { #expect(restored[index].data(forType:type) == bytes) }
        }
    }
}

@MainActor private func withMainFixture(_ body: (MainCommandFixture) async throws -> Void) async throws {
    let f = try await MainCommandFixture.make()
    do { try await body(f); try await f.finish() }
    catch { await f.close(); throw error }
}

@MainActor final class MainCommandFixture {
    let folder:URL, movie:URL, avMovie:URL, c:PlaybackCoordinator, runtime:CommandCatalogRuntime, core:MPVBackend
    let library:MediaLibrary, defaults:UserDefaults, suite:String, window:NSWindow, catalog:CommandCatalog
    var errors:[String]=[]
    var revealedURLs:[URL]=[]
    private var listener:Task<Void,Never>?
    private init(folder:URL,movie:URL,avMovie:URL,c:PlaybackCoordinator,runtime:CommandCatalogRuntime,core:MPVBackend,library:MediaLibrary,defaults:UserDefaults,suite:String,window:NSWindow,catalog:CommandCatalog) {
        self.folder=folder;self.movie=movie;self.avMovie=avMovie;self.c=c;self.runtime=runtime;self.core=core;self.library=library;self.defaults=defaults;self.suite=suite;self.window=window;self.catalog=catalog
        runtime.errorHandler = { [weak self] in self?.errors.append($0.message) }
        runtime.revealFiles = { [weak self] in self?.revealedURLs = $0 }
        runtime.systemService?.terminate = { [weak self] in
            self?.errors.append("Unexpected application termination request")
            Issue.record("An ordinary media command attempted to terminate the test runner")
        }
        runtime.systemService?.powerExecutor = { [weak self] _ in
            self?.errors.append("Unexpected power execution request")
            Issue.record("An ordinary media command attempted a system power action")
        }
        runtime.systemService?.powerConfirmation = { [weak self] _,_ in
            self?.errors.append("Unexpected power countdown request")
            Issue.record("An ordinary media command attempted a system power countdown")
            return false
        }
        listener = Task { [weak self, events=c.events] in for await event in events { if case .error(let error)=event { self?.errors.append(error.message) } } }
    }
    static func make() async throws -> MainCommandFixture {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-main-acceptance-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite="flayer.area.acceptance.main."+UUID().uuidString, defaults=try #require(UserDefaults(suiteName:suite))
        var systemPreferences=FlayerSystemCommandService.Preferences()
        systemPreferences.similarFiles = .selected; systemPreferences.preventScreensaver = false
        defaults.set(try JSONEncoder().encode(systemPreferences),forKey:FlayerSystemCommandService.defaultsKey)
        let a=folder.appendingPathComponent("a.srt"), b=folder.appendingPathComponent("b.srt"), chapters=folder.appendingPathComponent("chapters.ffmetadata")
        let cues="1\n00:00:02,000 --> 00:00:03,000\nAlpha\n\n2\n00:00:05,000 --> 00:00:06,000\nBeta\n\n3\n00:00:08,000 --> 00:00:09,000\nGamma\n"
        try cues.write(to:a,atomically:true,encoding:.utf8);try cues.replacingOccurrences(of:"Alpha",with:"Second").write(to:b,atomically:true,encoding:.utf8)
        try ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=6000\ntitle=First\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=6000\nEND=12000\ntitle=Second\n".write(to:chapters,atomically:true,encoding:.utf8)
        let movie=folder.appendingPathComponent("01 native.mkv"), avMovie=folder.appendingPathComponent("02 native.mp4")
        let ffmpeg=try #require(BackendToolLocator.executable("ffmpeg"))
        let generated=try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","testsrc2=duration=12:size=320x180:rate=10","-f","lavfi","-i","sine=frequency=330:duration=12","-f","lavfi","-i","sine=frequency=660:duration=12","-i",a.path,"-i",b.path,"-i",chapters.path,"-map","0:v","-map","0:v","-map","1:a","-map","2:a","-map","3:s","-map","4:s","-map_metadata","5","-c:v","libx264","-g","10","-keyint_min","10","-sc_threshold","0","-c:a","aac","-c:s","srt",movie.path])
        #expect(generated.status == 0)
        #expect(try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-i",movie.path,"-map","0:v:0","-map","0:a:0","-c","copy",avMovie.path]).status == 0)
        _=NSApplication.shared
        let library=MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        var configuration=PlaybackCoordinatorConfiguration(softwareRendering:false,audioEnabled:false,persistHistory:false)
        configuration.similarFiles = .selected
        let c=PlaybackCoordinator(configuration:configuration,playlist:PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json"),defaults:defaults),library:library,commandDefaults:defaults)
        let window=NSWindow(contentRect:.init(x:100,y:100,width:640,height:360),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.title="Flayer main native command acceptance";window.contentView=c.videoView
        window.level = .floating;window.hidesOnDeactivate=false;window.makeKeyAndOrderFront(nil)
        do {
            try await c.open(.init(source:.url(movie),autoplay:false,enginePreference:.mpv))
            let runtime=try #require(c.commandRuntime),core=try #require(c.mpv)
            let f=MainCommandFixture(folder:folder,movie:movie,avMovie:avMovie,c:c,runtime:runtime,core:core,library:library,defaults:defaults,suite:suite,window:window,catalog:try CommandCatalog())
            try await f.wait { c.model.tracks.count == 6 && c.model.selectedTracks[.subtitle] != nil }
            // Let the production media-open services settle before changing values.
            try await Task.sleep(nanoseconds:100_000_000)
            return f
        } catch { await c.shutdown();library.close();window.close();defaults.removePersistentDomain(forName:suite);try? FileManager.default.removeItem(at:folder);throw error }
    }
    func records(_ action:String)->[CommandCatalog.Record] { catalog.records.filter { $0.action?.name == action } }
    func runFirst(_ action:String) throws { try run(try #require(records(action).first)) }
    func run(_ record:CommandCatalog.Record) throws {
        let id=FlayerCommandID(rawValue:record.id)
        print("NATIVE_MAIN_COMMAND id=\(record.id) action=\(record.action?.name ?? "unknown") parameter=\(record.action?.parameter ?? "none")")
        guard runtime.state(of:id)?.isEnabled == true else { Issue.record("Disabled \(record.id): \(runtime.state(of:id)?.disabledReason ?? "missing")");throw MPVBackendError.operation("Disabled acceptance command") }
        #expect(runtime.perform(id));#expect(runtime.lastError == nil,"\(record.id): \(runtime.lastError?.message ?? "")")
    }
    func wait(_ predicate:() async->Bool) async throws { for _ in 0..<400 { if await predicate(){return};try await Task.sleep(nanoseconds:10_000_000) };Issue.record("Native acceptance timeout; errors=\(errors)");throw MPVBackendError.timedOut }
    func expectDouble(_ key:String,_ expected:Double,tolerance:Double=0.001) async throws {
        var actual:Double?
        do { try await wait { actual=try? await self.core.propertyDouble(key);return actual.map{abs($0-expected)<tolerance} ?? false } }
        catch { Issue.record("\(key): expected \(expected), actual \(String(describing:actual)); errors=\(errors)");throw error }
    }
    func expectString(_ key:String,_ check:@escaping(String)->Bool) async throws {
        var actual=""
        do { try await wait { actual=(try? await self.core.propertyString(key)) ?? "";return check(actual) } }
        catch { Issue.record("\(key): actual \(actual); errors=\(errors)");throw error }
    }
    func seek(_ seconds:Double) async throws { c.seek(.absolute(seconds));try await waitPosition(seconds) }
    func waitPosition(_ seconds:Double) async throws { try await wait { abs(self.c.model.position-seconds)<0.06 } }
    func finish() async throws { try await Task.sleep(nanoseconds:100_000_000);#expect(errors.isEmpty,"Unexpected native errors: \(errors)");await close() }
    func close() async { listener?.cancel();runtime.shutdown();await c.shutdown();c.playlist.flush();library.close();window.close();defaults.removePersistentDomain(forName:suite);try? FileManager.default.removeItem(at:folder) }
}
