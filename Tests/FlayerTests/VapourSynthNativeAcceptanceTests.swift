import AppKit
import CryptoKit
import MachO
import Testing
@testable import Flayer

/// No window, GPU, capture authorization, plugin installation or personal media.
@Suite("VapourSynth actual software-frame acceptance", .serialized)
@MainActor struct VapourSynthNativeAcceptanceTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_ACCEPTANCE"] == "1"

    @Test(.enabled(if:enabled))
    func settingsAndToggleChangeNativeFilterPixelsAndRestoreOriginalFrame() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-VapourSynth-acceptance-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:dir) }
        let movie = dir.appendingPathComponent("01 生成黑色视频.mp4"), script = dir.appendingPathComponent("02 最小任务.vpy")
        // mpv supplies video_in. Invert uses the source clip and retains frame properties.
        // https://mpv.io/manual/master/#video-filters-vapoursynth
        try writeScript(script)
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        #expect(try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","color=c=black:s=160x90:r=10:d=20","-c:v","libx264","-pix_fmt","yuv420p",movie.path]).status == 0)
        let suite = "flayer.vapoursynth.tests."+UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite));defer { defaults.removePersistentDomain(forName:suite) }
        var prefs = FlayerSystemCommandService.Preferences();prefs.preventScreensaver = false;prefs.similarFiles = .selected
        defaults.set(try JSONEncoder().encode(prefs),forKey:FlayerSystemCommandService.defaultsKey)
        let library = MediaLibrary(databaseURL:dir.appendingPathComponent("03 library.sqlite"))
        let c = PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,hardwareDecoding:false,persistHistory:false,
            playbackRangeStorageURL:dir.appendingPathComponent("04 ranges.json")),playlist:PlaylistStore(fileURL:dir.appendingPathComponent("05 playlist.json"),defaults:defaults),library:library,commandDefaults:defaults)
        var errors: [String] = []
        let listener = Task { for await event in c.events { if case .error(let error) = event { errors.append(error.category.rawValue) } } }
        defer { listener.cancel();library.close() }
        do {
            try await c.open(.init(source:.url(movie),autoplay:true,enginePreference:.mpv))
            let core = try #require(c.mpv), runtime = try #require(c.commandRuntime), system = try #require(runtime.systemService)
            try await core.setProperty("loop-file",string:"inf")
            let loaded = (0..<_dyld_image_count()).compactMap { index -> String? in
                guard let ptr = _dyld_get_image_name(index) else { return nil }
                let path = String(cString:ptr)
                return path.hasSuffix("/libmpv.2.dylib") || path.hasSuffix("/libmpv.dylib") ? path:nil
            }
            let actualLibrary = try #require(loaded.count == 1 ? loaded.first:nil,"Record one actual loaded libmpv image")
            let librarySHA = try hash(URL(fileURLWithPath:actualLibrary))
            if let expected = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_EXPECTED_MPV_SHA256"] {
                try #require(librarySHA == expected,"Actual loaded libmpv must match the frozen packaged library")
            }
            try recordIdentity(route:"Coordinator default-library service",actual:actualLibrary,sha:librarySHA,script:script)
            let settings = try #require(runtime.catalog.records.first { $0.action?.name == "system.vapoursynth" && $0.action?.parameter == "settings" })
            let toggle = try #require(runtime.catalog.records.first { $0.action?.name == "system.vapoursynth" && $0.action?.parameter == "toggle" })
            var chooserCalls = 0
            runtime.inputHandler = { request in
                #expect(request.purpose == .openPlaylist && request.allowedExtensions == ["vpy"])
                chooserCalls += 1;return .urls([script])
            }
            print("VS_STAGE Coordinator baseline")
            let before = try await frame(core,after:0,whereMean:{$0 < 8})
            func perform(_ record:CommandCatalog.Record) {
                #expect(runtime.state(of:.init(rawValue:record.id))?.isEnabled == true)
                #expect(runtime.perform(.init(rawValue:record.id)))
            }
            perform(settings)
            try await wait { !runtime.hasPendingCommands && system.preferences.vapoursynthEnabled }
            let vfEnabled = try #require(try await core.propertyString("vf"))
            try await verifyScriptArgument(core,script:script)
            print("VS_STAGE Coordinator settings nativeVS=\(vfEnabled.contains("vapoursynth")) errors=\(errors)")
            #expect(vfEnabled.contains("vapoursynth"))
            let enabled = try await frame(core,after:before.revision,whereMean:{$0 > 220})
            print("VS_STAGE Coordinator enabled mean=\(mean(enabled.rgba))")
            #expect(chooserCalls == 1)
            #expect(system.preferences.vapoursynthScript == script.path)
            #expect(c.configuration.extraMPVVideoFilter?.contains("vapoursynth") == true)
            perform(toggle)
            try await wait { !runtime.hasPendingCommands && !system.preferences.vapoursynthEnabled }
            let vfDisabled = try #require(try await core.propertyString("vf"))
            #expect(!vfDisabled.contains("vapoursynth"))
            let disabled = try await frame(core,after:enabled.revision,whereMean:{$0 < 8})
            print("VS_STAGE Coordinator disabled mean=\(mean(disabled.rgba))")
            #expect(disabled.rgba == before.rgba)
            #expect(c.configuration.extraMPVVideoFilter == nil)
            perform(toggle)
            try await wait { !runtime.hasPendingCommands && system.preferences.vapoursynthEnabled }
            let reenabled = try await frame(core,after:disabled.revision,whereMean:{$0 > 220})
            #expect(try await core.propertyString("vf")?.contains("vapoursynth") == true)
            perform(toggle)
            try await wait { !runtime.hasPendingCommands && !system.preferences.vapoursynthEnabled }
            let restored = try await frame(core,after:reenabled.revision,whereMean:{$0 < 8})
            #expect(restored.rgba == before.rgba)
            #expect(!runtime.hasPendingCommands && !c.hasPendingLegacyAdjustments)
            #expect(errors.isEmpty,"Actual runtime errors: \(errors)")
            if let path = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_RESULT_DIR"] {
                let output = URL(fileURLWithPath:path)
                let states: [(String,MPVSoftwareFrame)] = [("01 原始黑色",before),("02 VS反相白色",enabled),("03 关闭后恢复",restored)]
                for (name,value) in states { try value.writePNG(to:output.appendingPathComponent(name+".png")) }
                let summary:[String:Any] = ["settingsCommandID":settings.id,"toggleCommandID":toggle.id,"folderCommandExecuted":false,
                    "acceptancePath":"Coordinator default-library service route; actual library identity recorded separately",
                    "scriptSHA256":try hash(script),"libmpvActualLoadedPath":actualLibrary,"libmpvSHA256":librarySHA,
                    "testBinarySHA256":try hash(try #require(Bundle(for:BundleToken.self).executableURL)),
                    "renderer":"software","gpuCovered":false,"windowCreated":false,"chooserCalls":chooserCalls,
                    "nativeVapourSynthFilterPresent":vfEnabled.contains("vapoursynth"),"nativeFilterRemovedOnDisable":!vfDisabled.contains("vapoursynth"),
                    "beforeMeanRGB":mean(before.rgba),"enabledMeanRGB":mean(enabled.rgba),"restoredMeanRGB":mean(restored.rgba),
                    "originalFrameSHA256":digest(before.rgba),"enabledFrameSHA256":digest(enabled.rgba),"restoredFrameSHA256":digest(restored.rgba),
                    "pixelsRestoredExactly":restored.rgba == before.rgba,"runtimePending":runtime.hasPendingCommands,
                    "legacyPending":c.hasPendingLegacyAdjustments,"errorCategories":errors,"mediaSourcePathsOrScriptBodyInEvidence":false]
                try JSONSerialization.data(withJSONObject:summary,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("00 VS原生验收.json"),options:.withoutOverwriting)
            }
            await c.shutdown()
        } catch { await c.shutdown();throw error }
    }

    @Test(.enabled(if:enabled && ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_PACKAGED_LIBRARY"] != nil))
    func frozenPackagedLibraryDirectFilterChangesPixelsAndRestoresOriginal() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["FLAYER_VAPOURSYNTH_PACKAGED_LIBRARY"])
        let expectedSHA = try #require(env["FLAYER_VAPOURSYNTH_EXPECTED_PACKAGED_SHA256"])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-VS-packaged-core-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:dir) }
        let movie = dir.appendingPathComponent("01 black.mp4"), script = dir.appendingPathComponent("02 最小任务.vpy")
        try writeScript(script)
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        #expect(try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","color=c=black:s=160x90:r=10:d=20","-c:v","libx264","-pix_fmt","yuv420p",movie.path]).status == 0)
        let core = try MPVBackend(configuration:.init(libraryPath:path,audioEnabled:false,frameWidth:160,frameHeight:90,renderMode:.software,hardwareDecoding:false))
        do {
            let loaded = (0..<_dyld_image_count()).compactMap { index -> String? in
                guard let ptr = _dyld_get_image_name(index) else { return nil }
                let name = String(cString:ptr)
                return name.hasSuffix("/libmpv.2.dylib") || name.hasSuffix("/libmpv.dylib") ? name:nil
            }
            let actual = try #require(loaded.count == 1 ? loaded.first:nil,"Run direct packaged-core acceptance in its own process")
            try #require(try hash(URL(fileURLWithPath:actual)) == expectedSHA)
            try recordIdentity(route:"Direct frozen packaged core",actual:actual,sha:try hash(URL(fileURLWithPath:actual)),script:script)
            try await core.setProperty("loop-file",string:"inf")
            try await core.load(url:movie,autoplay:true);try await core.waitUntilReady()
            let before = try await frame(core,after:0,whereMean:{$0 < 8})
            print("VS_STAGE Direct baseline mean=\(mean(before.rgba))")
            let filter = "vapoursynth=file=%\(script.path.utf8.count)%"+script.path
            try await core.setProperty("vf",string:filter)
            let vf = try #require(try await core.propertyString("vf"));#expect(vf.contains("vapoursynth"))
            try await verifyScriptArgument(core,script:script)
            print("VS_STAGE Direct filter nativeVS=\(vf.contains("vapoursynth"))")
            let enabled = try await frame(core,after:before.revision,whereMean:{$0 > 220})
            try await core.setProperty("vf",string:"")
            let off = try #require(try await core.propertyString("vf"));#expect(!off.contains("vapoursynth"))
            let restored = try await frame(core,after:enabled.revision,whereMean:{$0 < 8})
            #expect(restored.rgba == before.rgba)
            if let result = env["FLAYER_VAPOURSYNTH_RESULT_DIR"] {
                let output = URL(fileURLWithPath:result)
                for (name,value) in [("01 包内core原始",before),("02 包内core反相",enabled),("03 包内core关闭恢复",restored)] { try value.writePNG(to:output.appendingPathComponent(name+".png")) }
                let summary:[String:Any] = ["acceptancePath":"Direct frozen packaged MPVBackend; not Coordinator/menu or packaged-app end-to-end",
                    "libmpvActualLoadedPath":actual,"libmpvSHA256":try hash(URL(fileURLWithPath:actual)),"expectedPackagedLibrarySHA256":expectedSHA,
                    "testBinarySHA256":try hash(try #require(Bundle(for:BundleToken.self).executableURL)),"scriptSHA256":try hash(script),
                    "nativeFilterPresent":vf.contains("vapoursynth"),"nativeFilterRemoved":!off.contains("vapoursynth"),
                    "beforeMeanRGB":mean(before.rgba),"enabledMeanRGB":mean(enabled.rgba),"restoredMeanRGB":mean(restored.rgba),
                    "originalFrameSHA256":digest(before.rgba),"enabledFrameSHA256":digest(enabled.rgba),"restoredFrameSHA256":digest(restored.rgba),
                    "pixelsRestoredExactly":restored.rgba == before.rgba,"renderer":"software","windowCreated":false,"gpuCovered":false]
                try JSONSerialization.data(withJSONObject:summary,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("00 包内core验收.json"),options:.withoutOverwriting)
            }
            await core.close()
        } catch { await core.close();throw error }
    }
    private func frame(_ core:MPVBackend,after revision:Int64,whereMean predicate:(Double)->Bool) async throws -> MPVSoftwareFrame {
        let deadline = ProcessInfo.processInfo.systemUptime+10
        var lastRevision = revision, lastMean:Double?, seen = 0, lastFrame:MPVSoftwareFrame?
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let value = try await core.softwareFrame(),value.revision > lastRevision {
                lastRevision = value.revision;seen += 1;let observed = mean(value.rgba);lastMean = observed;lastFrame = value
                if predicate(observed) { return value }
            }
            try await Task.sleep(for:.milliseconds(10))
        }
        let state = await core.playbackSnapshot(), vf = try await core.propertyString("vf")
        print("VS_FRAME_TIMEOUT seen=\(seen) revision=\(lastRevision) mean=\(lastMean.map(String.init(describing:)) ?? "none") state=\(state.state.rawValue) position=\(state.position) nativeVS=\(vf?.contains("vapoursynth") == true)")
        if let path = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_RESULT_DIR"] {
            let output = URL(fileURLWithPath:path)
            let graph = try await core.propertySnapshot(["vf"])
            let entries: [[String:Any]] = (graph.values["vf"]?.items ?? []).map {
                ["name":$0["name"].text as Any? ?? NSNull(),"enabled":$0["enabled"].bool as Any? ?? NSNull()]
            }
            var diagnostic:[String:Any] = ["status":"failedPixelExpectation","framesObserved":seen,"lastRevision":lastRevision,
                "meanRGB":lastMean as Any? ?? NSNull(),"nativeState":state.state.rawValue,"position":state.position,
                "nativeWidth":state.width,"nativeHeight":state.height,"nativeFilterEntries":entries,
                "windowCreated":false,"gpuCovered":false]
            let nativeRead = output.appendingPathComponent("92 native读取脚本.vpy")
            diagnostic["nativeEntryMarkerExists"] = FileManager.default.fileExists(atPath:output.appendingPathComponent("91 native执行入口.txt").path)
            diagnostic["nativeReadWitnessExists"] = FileManager.default.fileExists(atPath:nativeRead.path)
            if FileManager.default.fileExists(atPath:nativeRead.path) { diagnostic["nativeReadWitnessSHA256"] = try hash(nativeRead) }
            let facts = output.appendingPathComponent("93 native节点条件.txt")
            if FileManager.default.fileExists(atPath:facts.path) { diagnostic["nativeNodeFacts"] = try String(contentsOf:facts,encoding:.utf8) }
            if let lastFrame { try lastFrame.writePNG(to:output.appendingPathComponent("98 超时软件帧.png"));diagnostic["softwareFrameSHA256"] = digest(lastFrame.rgba) }
            do { try await core.snapshot(to:output.appendingPathComponent("99 native截图.png"));diagnostic["nativeScreenshotCreated"] = true }
            catch { diagnostic["nativeScreenshotCreated"] = false;diagnostic["nativeScreenshotErrorType"] = String(describing:type(of:error)) }
            try JSONSerialization.data(withJSONObject:diagnostic,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("97 像素失败诊断.json"),options:.withoutOverwriting)
        }
        throw MPVBackendError.timedOut
    }
    private func wait(_ predicate:()->Bool) async throws {
        for _ in 0..<1000 { if predicate() { return };try await Task.sleep(for:.milliseconds(10)) }
        throw MPVBackendError.timedOut
    }
    private func mean(_ data:Data) -> Double {
        var sum:UInt64 = 0
        for i in stride(from:0,to:data.count,by:4) { sum += UInt64(data[i])+UInt64(data[i+1])+UInt64(data[i+2]) }
        return Double(sum)/Double(data.count/4*3)
    }
    private func digest(_ data:Data)->String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
    private func hash(_ path:URL) throws -> String { digest(try Data(contentsOf:path)) }
    private func recordIdentity(route:String,actual:String,sha:String,script:URL) throws {
        guard let path = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_RESULT_DIR"] else { return }
        let body = try String(contentsOf:script,encoding:.utf8)
        let value:[String:Any] = ["route":route,"libmpvActualLoadedPath":actual,"libmpvSHA256":sha,
            "scriptSHA256":try hash(script),"scriptBytes":body.utf8.count,"setOutputCallCount":body.components(separatedBy:".set_output(").count-1,
            "usesFrameEval":body.contains(".FrameEval("),"diagnosticReadWitnessMode":ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_READ_WITNESS"] == "1",
            "testBinarySHA256":try hash(try #require(Bundle(for:BundleToken.self).executableURL)),"windowCreated":false,"gpuCovered":false]
        try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path).appendingPathComponent("90 实际库身份.json"),options:.withoutOverwriting)
        try Data(body.utf8).write(to:URL(fileURLWithPath:path).appendingPathComponent("95 本次实际脚本.vpy"),options:.withoutOverwriting)
    }
    private func verifyScriptArgument(_ core:MPVBackend,script:URL) async throws {
        let state = try await core.propertySnapshot(["vf"])
        let row = try #require(state.values["vf"]?.items.first { $0["name"].text == "vapoursynth" })
        let parsed = try #require(row["params"]["file"].text)
        try #require(parsed == script.path,"Native parsed script file must be the exact generated file")
        if let path = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_RESULT_DIR"] {
            let value:[String:Any] = ["nativeFileArgumentMatchesGenerated":parsed == script.path,"configuredFileSHA256":try hash(script),
                "nativeEntryEnabled":row["enabled"].bool as Any? ?? NSNull(),"configuredArgumentDoesNotProveExecution":true]
            try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path).appendingPathComponent("94 native脚本参数.json"),options:.withoutOverwriting)
        }
    }
    private func writeScript(_ script:URL) throws {
        let minimal = "import vapoursynth as vs\nvs.core.std.Invert(video_in).set_output()\n"
        var body = minimal
        if ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_READ_WITNESS"] == "1",
           let path = ProcessInfo.processInfo.environment["FLAYER_VAPOURSYNTH_RESULT_DIR"] {
            func py(_ value:String)->String { "'"+value.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"'",with:"\\'")+"'" }
            let root = URL(fileURLWithPath:path)
            body = "open(\(py(root.appendingPathComponent("91 native执行入口.txt").path)), 'w').write('entered')\n" + minimal +
                "with open(\(py(script.path)), 'rb') as _qa_source:\n    with open(\(py(root.appendingPathComponent("92 native读取脚本.vpy").path)), 'wb') as _qa_witness:\n        _qa_witness.write(_qa_source.read())\n" +
                "_qa_output = vs.get_output(0)\n_qa_node = getattr(_qa_output, 'clip', _qa_output)\n" +
                "with open(\(py(root.appendingPathComponent("93 native节点条件.txt").path)), 'w') as _qa_facts:\n    _qa_facts.write('inputFormat=' + str(getattr(video_in.format, 'name', 'unknown')) + '\\noutputFormat=' + str(getattr(_qa_node.format, 'name', 'unknown')) + '\\noutputIsInput=' + str(_qa_node is video_in) + '\\nsetOutputCalls=1\\nusesFrameEval=False\\n')\n"
        }
        try body.write(to:script,atomically:true,encoding:.utf8)
    }
    private final class BundleToken:NSObject {}
}
