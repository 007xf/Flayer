import AppKit
import Foundation
import Testing
@testable import Flayer

/// T1/A: original catalog IDs, real coordinator and native property read-back.
/// `video.shaders/folder` is deliberately left for packaged GUI acceptance.
@Suite("Video catalog parameter acceptance", .serialized)
@MainActor struct CommandCatalogVideoNativeTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled))
    func allImageFilterParametersToggleActualNativeGraphs() async throws {
        try await withPlayer { p in
            let filters: [(String,String)] = [("3","gblur="),("5","normalize="),("6","colorlevels="),("7","deblock="),
                ("9","hqdn3d="),("10","atadenoise"),("11","chromashift="),("12","cas="),("14","framerate=")]
            for (suffix, fragment) in filters {
                let key = "101_0_11_10_" + suffix
                try await p.run(key) { (try await p.text("vf")).contains(fragment) }
                #expect(p.runtime.state(of: .init(rawValue: "flayer.menu." + key))?.isChecked == true)
                try await p.run(key) { !(try await p.text("vf")).contains(fragment) }
                #expect(p.runtime.state(of: .init(rawValue: "flayer.menu." + key))?.isChecked == false)
            }
            try await p.run("101_0_11_10_2") { try await p.rotation(90) }
            try await p.run("101_0_11_10_2") { try await p.rotation(0) }
        }
    }

    @Test(.enabled(if: enabled))
    func panPixelUnitsMarginsAndFramePresetReadBackNativeGeometry() async throws {
        try await withPlayer { p in
            let pans: [(String,Double,Double)] = [("101_0_11_8_14",-0.01,0),("101_0_11_8_15",0.01,0),
                ("101_0_11_8_16",0,-0.01),("101_0_11_8_17",0,0.01),("101_0_17_10",0.01,0),
                ("101_0_17_11",-0.01,0),("101_0_17_12",0,-0.01),("101_0_17_13",0,0.01)]
            for (key,x,y) in pans {
                try await p.c.advancedMedia.applyGeometry(.init())
                try await p.run(key) { try await p.geometry(x:x,y:y,sx:1,sy:1) }
                try await p.run("101_0_11_8_13") { try await p.geometry(x:0,y:0,sx:1,sy:1) }
            }
            var moved = AdvancedVideoGeometry(); moved.panX = 0.2; moved.panY = -0.1; moved.scaleX = 1.2; moved.scaleY = 1.3
            try await p.c.advancedMedia.applyGeometry(moved)
            try await p.run("101_0_17_14") { try await p.geometry(x:0,y:0,sx:1,sy:1) }
            p.perform("101_0_11_8_11")
            #expect(p.video.preferences.pixelUnits)
            try await p.run("101_0_11_8_15") { abs(try await p.number("video-pan-x") - 1.0 / 320) < 0.00001 }
            try await p.run("101_0_11_8_17") { abs(try await p.number("video-pan-y") - 1.0 / 180) < 0.00001 }
            p.perform("101_0_11_8_11")
            #expect(!p.video.preferences.pixelUnits)
            try await p.run("101_0_11_8_15") { abs(try await p.number("video-pan-x") - (1.0 / 320 + 0.01)) < 0.00001 }
            print("VIDEO_PARAMETER_PASS key=101_0_11_8_11")
            try await p.run("101_0_18_20") { !(try await p.flag("keepaspect-window")) }
            try await p.run("101_0_18_20") { try await p.flag("keepaspect-window") }
            try await p.run("101_0_18_22") { try await p.flag("sub-ass-force-margins") }
            try await p.run("101_0_18_22") { !(try await p.flag("sub-ass-force-margins")) }
            for (suffix, value) in [("0",0.09),("1",0.18),("2",0.27),("3",0.0)] {
                let key = "101_0_18_23_" + suffix
                try await p.run(key) { let bottom=try await p.number("video-margin-ratio-bottom"),align=try await p.number("video-align-y");return abs(bottom-value)<0.0001 && abs(align-(suffix == "3" ? -1:0))<0.0001 }
                try await p.run(key) { let bottom=try await p.number("video-margin-ratio-bottom"),align=try await p.number("video-align-y");return abs(bottom)<0.0001 && abs(align)<0.0001 }
            }
            try await p.run("101_0_18_23_4") { abs(try await p.number("video-align-y") + 1) < 0.0001 }
            #expect(p.video.preferences.reserveWithoutSubtitles)
            p.c.select(track: nil, kind: .subtitle)
            try await p.wait { try await p.text("sid") == "no" }
            try await p.video.subtitleSelectionChanged()
            #expect(abs(try await p.number("video-align-y") + 1) < 0.0001)
            try await p.run("101_0_18_23_4") { abs(try await p.number("video-align-y")) < 0.0001 }
            #expect(!p.video.preferences.reserveWithoutSubtitles)
            p.video.update { $0.reserveSubtitleLines = 0; $0.bottomMarginPercent = 10; $0.bottomMarginOnlyWithSubtitles = false }
            try await p.video.applyMargins()
            try await p.run("101_0_11_9_9") { abs(try await p.number("video-margin-ratio-bottom")) < 0.0001 }
            try await p.run("101_0_11_9_9") { abs(try await p.number("video-margin-ratio-bottom") - 0.1) < 0.0001 }
            p.video.update { $0.screenMargins = [0.02,0.03,0.04,0.05]; $0.bottomMarginPercent = 0 }
            try await p.video.applyMargins()
            try await p.run("101_0_17_24") { abs(try await p.number("video-margin-ratio-top")) < 0.0001 }
            await p.video.setFullscreen(true, clearBottom: 0)
            #expect(abs(try await p.number("video-margin-ratio-top") - 0.02) < 0.0001)
            try await p.run("101_0_17_24") { abs(try await p.number("video-margin-ratio-left") - 0.03) < 0.0001 }
            await p.video.setFullscreen(false, clearBottom: 0)
            #expect(abs(try await p.number("video-margin-ratio-bottom") - 0.04) < 0.0001)
            try await p.c.advancedMedia.applyGeometry(moved)
            p.runtime.inputHandler = { request in #expect(request.purpose == .framePresets); return .text("QA preset") }
            try await p.run("101_0_17_0_0") { p.video.preferences.framePresets["QA preset"] == [1.2,1.3,0.2,-0.1] }
            try await p.c.advancedMedia.applyGeometry(.init())
            try await p.run("101_0_17_0_0") { try await p.geometry(x:0.2,y:-0.1,sx:1.2,sy:1.3) }
        }
    }

    @Test(.enabled(if: enabled))
    func stereoInputAndEveryOptionReachNativeGraphAndPersistedState() async throws {
        try await withPlayer { p in
            p.video.update { $0.stereoMode = .always; $0.stereoFromFileName = false; $0.stereoOutput = 9 }
            try await p.video.applyStereo()
            try await p.run("101_0_11_3_4") { (try await p.text("vf")).contains("stereo3d=sbs2l:arcd") }
            try await p.run("101_0_11_3_5") { (try await p.text("vf")).contains("stereo3d=ab2l:arcd") }
            try await p.run("101_0_11_3_6") { !(try await p.text("vf")).contains("stereo3d=") }
            try await p.run("101_0_11_3_4") { (try await p.text("vf")).contains("stereo3d=sbs2l:arcd") }
            try await p.run("101_0_11_3_8") { (try await p.text("vf")).contains("stereo3d=sbsl:arcd") }
            try await p.run("101_0_11_3_8") { (try await p.text("vf")).contains("stereo3d=sbs2l:arcd") }
            try await p.run("101_0_11_3_9") { (try await p.text("vf")).contains("stereo3d=sbs2r:arcd") }
            try await p.run("101_0_11_3_9") { (try await p.text("vf")).contains("stereo3d=sbs2l:arcd") }
            let renamed = p.folder.appendingPathComponent("02 QA.FTAB.mkv")
            try FileManager.default.copyItem(at: p.movie, to: renamed)
            try await p.c.open(.init(source: .url(renamed), autoplay: false, enginePreference: .mpv))
            try await p.run("101_0_11_3_10") { (try await p.text("vf")).contains("stereo3d=abl:arcd") }
            try await p.run("101_0_11_3_10") { (try await p.text("vf")).contains("stereo3d=sbs2l:arcd") }
            let reopened = FlayerVideoCommandService(coordinator: p.c, defaults: p.defaults)
            #expect(reopened.preferences == p.video.preferences)
        }
    }

    @Test(.enabled(if: enabled))
    func nullRendererHDRICCAutoRotateAndShaderParametersReadBackNativeState() async throws {
        try await withPlayer { p in
            for key in ["101_0_11_1_13","101_0_11_1_14"] {
                try await p.run(key) { try await p.text("vid") == "no" }
                #expect(p.video.nullRenderer)
                try await p.run("101_0_11_1_1") { try await p.text("vid") != "no" }
                #expect(!p.video.nullRenderer)
            }
            try await p.run("101_0_11_2_11") { let trc=try await p.text("target-trc"),prim=try await p.text("target-prim");return trc == "pq" && prim == "bt.2020" }
            try await p.run("101_0_11_2_11") { let trc=try await p.text("target-trc"),prim=try await p.text("target-prim");return trc == "auto" && prim == "auto" }
            try await p.run("101_0_11_2_9") { try await p.flag("icc-profile-auto") }
            try await p.run("101_0_11_2_9") { !(try await p.flag("icc-profile-auto")) }
            let portrait = p.folder.appendingPathComponent("03 portrait.mp4")
            let tool = try #require(BackendToolLocator.executable("ffmpeg"))
            #expect(try await BackendProcess.run(executable: tool, arguments: ["-v","error","-f","lavfi","-i","testsrc2=s=180x320:r=10:d=2","-c:v","libx264",portrait.path]).status == 0)
            try await p.c.open(.init(source: .url(portrait), autoplay: false, enginePreference: .mpv))
            var manual = p.c.currentVideoAdjustments; manual.rotationDegrees = 180
            p.c.setVideoAdjustments(manual)
            try await p.wait { try await p.rotation(180) }
            for (key, angle) in [("101_0_11_11_5",90.0),("101_0_11_11_6",270.0)] {
                try await p.run(key) { try await p.rotation(Int(angle)) }
                try await p.run(key) { try await p.rotation(180) }
                #expect(p.video.preferences.autoRotate == .none)
            }
            // adaptiveSharpenCAS belongs to the compatibility pack; without it a bundled open-source shader stands in.
            let preID = CompatibilityPack.shaderPortsInstalled ? "adaptiveSharpenCAS" : "anime4kClamp", postID = "invert"
            let pre = FlayerShaderPreset(id:"qa.pre",name:"QA pre",shaderIDs:[preID])
            let post = FlayerShaderPreset(id:"qa.post",name:"QA post",shaderIDs:[postID])
            p.runtime.inputHandler = { request in #expect(request.purpose == .shaderStack); return .shaderPreset(pre) }
            try await p.run("101_0_11_2_1_3") { let matches=try await p.shaderListMatchesService();return p.video.shaderPaths.count == 1 && matches }
            p.runtime.inputHandler = { _ in .shaderPreset(post) }
            try await p.run("101_0_11_2_4_3") { let matches=try await p.shaderListMatchesService();return p.video.shaderPaths.count == 2 && matches }
            // The chain editor receives the stack it edits and may return any shaders in any order.
            let custom = ["grayscale","ravuLiteR3","sharpen"]
            p.runtime.inputHandler = { request in
                #expect(request.currentText == "缩放前着色器" && request.currentList == [preID])
                return .shaderPreset(FlayerShaderPreset(id:"flayer.shaders.custom",name:"自定义着色器链",shaderIDs:custom))
            }
            try await p.run("101_0_11_2_1_3") { let matches=try await p.shaderListMatchesService();return p.video.preferences.preShaders == custom && p.video.shaderPaths.count == 4 && matches }
            p.runtime.inputHandler = { request in
                #expect(request.currentText == "缩放后着色器" && request.currentList == [postID])
                return .shaderPreset(post)
            }
            try await p.run("101_0_11_2_4_3") { let matches=try await p.shaderListMatchesService();return p.video.shaderPaths.count == 4 && matches }
            for (key, enabled) in [("101_0_11_2_1_0",false),("101_0_11_2_1_1",true),("101_0_11_2_0",false),("101_0_11_2_0",true)] {
                try await p.run(key) { let matches=try await p.shaderListMatchesService();return p.video.preferences.preShadersEnabled == enabled && matches }
            }
            for (key, enabled) in [("101_0_11_2_4_0",false),("101_0_11_2_4_1",true),("101_0_11_2_3",false),("101_0_11_2_3",true)] {
                try await p.run(key) { let matches=try await p.shaderListMatchesService();return p.video.preferences.postShadersEnabled == enabled && matches }
            }
            try await p.run("101_0_11_2_6") { try await p.shaderListMatchesService() }
        }
    }

    /// 按宽高比自动旋转 applies when a portrait file opens (its picture size arrives after the open
    /// returns when paused), and switching it off with nothing open restores the angle for the next file.
    @Test(.enabled(if: enabled))
    func autoRotationFollowsOpensAndTurnsOffWithNothingOpen() async throws {
        try await withPlayer { p in
            let portrait = p.folder.appendingPathComponent("05 portrait.mp4")
            let tool = try #require(BackendToolLocator.executable("ffmpeg"))
            #expect(try await BackendProcess.run(executable: tool, arguments: ["-v","error","-f","lavfi","-i","testsrc2=s=180x320:r=10:d=3","-c:v","libx264",portrait.path]).status == 0)
            p.video.update { $0.autoRotate = .quarter }
            try await p.c.open(.init(source: .url(portrait), autoplay: false, enginePreference: .mpv))
            try await p.wait { try await p.rotation(90) }
            p.c.close()
            p.video.update { $0.autoRotate = .none }
            try p.video.applyAutoRotate()
            #expect(p.c.currentVideoAdjustments.rotationDegrees == 0, "Switched off with nothing open: the automatic angle is undone")
            try await p.c.open(.init(source: .url(p.movie), autoplay: false, enginePreference: .mpv))
            try await p.wait { try await p.rotation(0) }
            // A rotation chosen by hand after auto-rotation is kept when auto-rotation is switched off.
            p.video.update { $0.autoRotate = .quarter }
            try await p.c.open(.init(source: .url(portrait), autoplay: false, enginePreference: .mpv))
            try await p.wait { try await p.rotation(90) }
            var manual = p.c.currentVideoAdjustments; manual.rotationDegrees = 180
            p.c.setVideoAdjustments(manual)
            try await p.wait { try await p.rotation(180) }
            p.video.update { $0.autoRotate = .none }
            try p.video.applyAutoRotate()
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(try await p.rotation(180), "Switching auto-rotation off does not undo a manual rotation")
        }
    }

    @Test(.enabled(if: enabled))
    func visualizationAndAlbumArtToggleActualAudioGraph() async throws {
        try await withPlayer { p in
            let audio = p.folder.appendingPathComponent("04 Audio.wav")
            let tool = try #require(BackendToolLocator.executable("ffmpeg"))
            #expect(try await BackendProcess.run(executable: tool, arguments: ["-v","error","-f","lavfi","-i","sine=f=440:d=3","-c:a","pcm_s16le",audio.path]).status == 0)
            try await p.c.open(.init(source: .url(audio), autoplay: false, enginePreference: .mpv))
            try await p.run("101_0_6_1") { try await p.text("audio-display") == "no" }
            try await p.run("101_0_6_1") { try await p.text("audio-display") == "embedded-first" }
            try await p.run("101_0_6_0") { (try await p.text("lavfi-complex")).contains("showcqt=") }
            try await p.run("101_0_6_0") { try await p.text("lavfi-complex") == "" }
        }
    }

    @MainActor private final class Player {
        let c: PlaybackCoordinator, runtime: CommandCatalogRuntime, video: FlayerVideoCommandService, core: MPVBackend
        let folder: URL, movie: URL, defaults: UserDefaults
        var errors: [String] = []
        var listener: Task<Void,Never>?
        init(c:PlaybackCoordinator,core:MPVBackend,folder:URL,movie:URL,defaults:UserDefaults) throws {
            self.c=c; self.core=core; self.folder=folder; self.movie=movie;self.defaults=defaults
            runtime = try #require(c.commandRuntime);video = try #require(runtime.videoService)
            listener = Task { [weak self] in for await event in c.events { if case .error(let e) = event { self?.errors.append(e.message) } } }
        }
        func text(_ key:String) async throws ->String { try await core.propertyString(key) ?? "" }
        func number(_ key:String) async throws ->Double { guard let value=try await core.propertyDouble(key) else { throw MPVBackendError.operation("Missing native number: "+key) };return value }
        func flag(_ key:String) async throws ->Bool { guard let value=try await core.propertyFlag(key) else { throw MPVBackendError.operation("Missing native flag: "+key) };return value }
        func rotation(_ angle:Int) async throws ->Bool {
            let native=try await number("video-rotate")
            return abs(native-Double(angle)) < 0.001 && c.currentVideoAdjustments.rotationDegrees == angle
        }
        func perform(_ key:String) {
            let id=FlayerCommandID(rawValue:"flayer.menu."+key)
            #expect(runtime.state(of:id)?.isEnabled == true,"Disabled: \(key), \(runtime.state(of:id)?.disabledReason ?? "")")
            #expect(runtime.perform(id))
        }
        func run(_ key:String,_ predicate:() async throws ->Bool) async throws {
            perform(key)
            do { try await wait(predicate) }
            catch { Issue.record("\(key) failed; native errors \(errors)");throw error }
            #expect(errors.isEmpty,"\(key): \(errors)")
            print("VIDEO_PARAMETER_PASS key=\(key)")
        }
        func wait(_ predicate:() async throws ->Bool) async throws {
            for _ in 0..<300 { if try await predicate() { return };try await Task.sleep(nanoseconds:10_000_000) };throw MPVBackendError.timedOut
        }
        func geometry(x:Double,y:Double,sx:Double,sy:Double) async throws ->Bool {
            let values = try await core.propertySnapshot(["video-pan-x","video-pan-y","video-scale-x","video-scale-y"])
            let actual = ["video-pan-x","video-pan-y","video-scale-x","video-scale-y"].map { values.values[$0]?.double ?? .nan }
            return zip(actual,[x,y,sx,sy]).allSatisfy { abs($0-$1) < 0.00001 }
        }
        func shaderListMatchesService() async throws ->Bool {
            let state=try await core.propertySnapshot(["glsl-shaders"])
            return state.values["glsl-shaders"]?.items.compactMap(\.text) == video.shaderPaths
        }
    }
    private func withPlayer(_ test:(Player) async throws ->Void) async throws {
        _ = NSApplication.shared
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-video-catalog-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:folder) }
        let suite="flayer.area.acceptance.video."+UUID().uuidString, defaults=try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let subtitle=folder.appendingPathComponent("01 Cue.srt"),movie=folder.appendingPathComponent("01 Video.mkv")
        try "1\n00:00:00,000 --> 00:00:08,000\nGenerated QA subtitle\n".write(to:subtitle,atomically:true,encoding:.utf8)
        let ffmpeg=try #require(BackendToolLocator.executable("ffmpeg"))
        #expect(try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","testsrc2=s=320x180:r=10:d=8","-f","lavfi","-i","sine=f=330:d=8","-i",subtitle.path,"-map","0","-map","1","-map","2","-c:v","libx264","-c:a","aac","-c:s","srt",movie.path]).status == 0)
        let library=MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        let c=PlaybackCoordinator(configuration:.init(softwareRendering:false,audioEnabled:false,persistHistory:false),playlist:PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json")),library:library,commandDefaults:defaults)
        let runtime=try #require(c.commandRuntime)
        runtime.videoService=FlayerVideoCommandService(coordinator:c,defaults:defaults,shaderCacheRoot:folder.appendingPathComponent("shader-cache"))
        runtime.mediaService=FlayerMediaCommandService(coordinator:c,defaults:defaults)
        runtime.systemService=FlayerSystemCommandService(coordinator:c,defaults:defaults)
        let window=NSWindow(contentRect:.init(x:120,y:120,width:640,height:360),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=c.videoView;window.title="Flayer 视频命令验收";window.orderFront(nil)
        defer { window.orderOut(nil) }
        do {
            try await c.open(.init(source:.url(movie),autoplay:false,enginePreference:.mpv))
            let core=try #require(c.mpv),p=try Player(c:c,core:core,folder:folder,movie:movie,defaults:defaults)
            try await p.wait { c.model.selectedTracks[.subtitle] != nil }
            do { try await test(p);#expect(p.errors.isEmpty);p.listener?.cancel();await c.shutdown();library.close() }
            catch { p.listener?.cancel();await c.shutdown();library.close();throw error }
        } catch { await c.shutdown();library.close();throw error }
    }
}
