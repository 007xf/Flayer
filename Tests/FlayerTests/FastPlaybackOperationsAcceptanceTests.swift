import AppKit
import CryptoKit
import Testing
@testable import Flayer

@Suite("Fifty rapid playback operations retain actual final state", .serialized)
@MainActor struct FastPlaybackOperationsAcceptanceTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_FAST_OPERATIONS_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled))
    func fiftyOverlappingFileRequestsLeaveOnlyTheLastNativeIdentityAndGeneration() async throws {
        let f = try await Fixture(); defer { f.finish() }
        do {
            try await f.c.open(.init(source:.url(f.files[0]),autoplay:false,enginePreference:.mpv))
            let before = f.c.generation
            var entered = -1, jobs: [Task<Void,Error>] = []
            let dispatchStarted = ProcessInfo.processInfo.systemUptime
            for index in 0..<50 {
                jobs.append(Task {
                    entered = index
                    try await f.c.open(.init(source:.url(f.files[index%2]),autoplay:false,enginePreference:.mpv))
                })
                // Acknowledge entry order only; do not wait for media readiness.
                while entered < index { await Task.yield() }
            }
            let dispatchSeconds = ProcessInfo.processInfo.systemUptime-dispatchStarted
            var completed = 0, cancelled = 0, unexpected: [String] = []
            for (index,job) in jobs.enumerated() {
                switch await job.result {
                case .success: completed += 1
                case .failure(let error):
                    if error is CancellationError || (error as? FlayerError)?.category == .cancelled {
                        cancelled += 1
                        #expect(index != 49, "The final requested file cannot be cancelled")
                    } else { unexpected.append(String(describing:type(of:error)));Issue.record("Unexpected file-request error at index \(index): \(error)") }
                }
            }
            #expect(completed+cancelled == 50 && unexpected.isEmpty)
            try await f.waitIdle()
            let core = try #require(f.c.mpv), native = await core.playbackSnapshot()
            let nativeGeneration: UInt64? = try f.field("nativeGeneration",as:Optional<UInt64>.self)
            let nativePath = try await core.propertyString("path")
            #expect(f.c.originalSource?.url == f.files[1])
            #expect(f.c.model.media?.sourceURL == f.files[1])
            #expect(nativePath == f.files[1].path)
            #expect(f.c.generation == before+50)
            #expect(nativeGeneration == native.generation)
            #expect(native.width == 224 && native.height == 126 && native.state == .paused)
            try await Task.sleep(for:.milliseconds(200))
            #expect(try await core.propertyString("path") == f.files[1].path)
            #expect((await core.playbackSnapshot()).generation == native.generation)
            try f.assertNoUnexpectedEvents()
            try f.write("01 快速切源.json",["requested":50,"completed":completed,"expectedCancelled":cancelled,
                "unexpectedErrorTypes":unexpected,"dispatchSeconds":dispatchSeconds,
                "lastSourceIdentityMatches":f.c.originalSource?.url == f.files[1] && f.c.model.media?.sourceURL == f.files[1],
                "nativePathMatches":nativePath == f.files[1].path,"coordinatorGeneration":f.c.generation,"nativeGeneration":native.generation,
                "nativeGenerationMatchesCoordinatorToken":nativeGeneration == native.generation,"width":native.width,"height":native.height,
                "pending":try f.pendingCounts()])
            await f.c.shutdown()
        } catch { await f.c.shutdown();throw error }
    }

    @Test(.enabled(if: enabled))
    func fiftyImmediateSeeksSettleAtTheLastNativePositionAndDrainTheirQueue() async throws {
        let f = try await Fixture();defer { f.finish() }
        do {
            try await f.c.open(.init(source:.url(f.files[1]),autoplay:false,enginePreference:.mpv))
            let core = try #require(f.c.mpv), generation = f.c.generation
            let started = ProcessInfo.processInfo.systemUptime
            for index in 0..<50 { f.c.seek(.absolute(index == 49 ? 12.25 : Double(index%19)*0.41)) }
            let dispatchSeconds = ProcessInfo.processInfo.systemUptime-started, queued = try f.pendingCounts()["coordinatorCommands"] ?? -1
            #expect(queued == 50)
            try await f.waitIdle()
            try await f.wait {
                let position = try await core.propertyDouble("time-pos") ?? -1
                let seeking = try await core.propertyString("seeking")
                return abs(position-12.25) <= 0.1 && seeking == "no" && abs(f.c.model.position-12.25) <= 0.1
            }
            let native = await core.playbackSnapshot(), position = try #require(try await core.propertyDouble("time-pos"))
            #expect(abs(position-12.25) <= 0.1 && abs(native.position-12.25) <= 0.1)
            #expect(f.c.generation == generation)
            #expect(try await core.propertyString("path") == f.files[1].path)
            try await Task.sleep(for:.milliseconds(200))
            #expect(abs((try await core.propertyDouble("time-pos") ?? -1)-12.25) <= 0.1)
            try f.assertNoUnexpectedEvents()
            try f.write("02 快速定位.json",["requested":50,"queuedBeforeYield":queued,"dispatchSeconds":dispatchSeconds,
                "target":12.25,"nativePosition":position,"modelPosition":f.c.model.position,"allowedErrorSeconds":0.1,
                "nativePathMatches":try await core.propertyString("path") == f.files[1].path,
                "generationUnchanged":f.c.generation == generation,"pending":try f.pendingCounts()])
            await f.c.shutdown()
        } catch { await f.c.shutdown();throw error }
    }

    @Test(.enabled(if: enabled))
    func fiftyVideoAndAudioFilterTogglesRetainNativeGraphsThenReallyTurnOff() async throws {
        let f = try await Fixture();defer { f.finish() }
        do {
            try await f.c.open(.init(source:.url(f.files[0]),autoplay:false,enginePreference:.mpv))
            let core = try #require(f.c.mpv), runtime = try #require(f.c.commandRuntime)
            let video = try #require(runtime.catalog.records.first { $0.action?.name == "video.imageFilter" && $0.action?.parameter == "soften" })
            let audio = try #require(runtime.catalog.records.first { $0.action?.name == "audio.fx" && $0.action?.parameter == "reverb" })
            func perform(_ record: CommandCatalog.Record) {
                #expect(runtime.state(of:.init(rawValue:record.id))?.isEnabled == true)
                #expect(runtime.perform(.init(rawValue:record.id)))
            }
            perform(video);perform(audio)
            try await f.waitIdle()
            #expect(try await core.propertyString("vf")?.contains("gblur=") == true)
            #expect(try await core.propertyString("af")?.contains("aecho=") == true)
            let started = ProcessInfo.processInfo.systemUptime
            for _ in 0..<50 { perform(video);perform(audio) }
            let dispatchSeconds = ProcessInfo.processInfo.systemUptime-started
            let runtimeQueued = try f.pendingCounts()["runtimeCommands"] ?? -1
            #expect(runtimeQueued == 100)
            try await f.waitIdle()
            let vf = try #require(try await core.propertyString("vf"))
            let af = try #require(try await core.propertyString("af"))
            #expect(vf.contains("gblur=") && af.contains("aecho="))
            #expect(runtime.videoService?.preferences.imageFilters.contains("soften") == true)
            #expect(runtime.mediaService?.preferences.audioFX.contains("reverb") == true)
            perform(video);perform(audio)
            try await f.waitIdle()
            let vfOff = try #require(try await core.propertyString("vf"))
            let afOff = try #require(try await core.propertyString("af"))
            #expect(!vfOff.contains("gblur=") && !afOff.contains("aecho="))
            try f.assertNoUnexpectedEvents()
            try f.write("03 快速滤镜.json",["videoToggles":50,"audioToggles":50,"queuedBeforeYield":runtimeQueued,
                "dispatchSeconds":dispatchSeconds,"videoCommandID":video.id,"audioCommandID":audio.id,
                "nativeVideoFilterOnAfterBurst":vf.contains("gblur="),"nativeAudioFilterOnAfterBurst":af.contains("aecho="),
                "nativeVideoFilterOffAfterExplicitToggle":!vfOff.contains("gblur="),"nativeAudioFilterOffAfterExplicitToggle":!afOff.contains("aecho="),
                "nativeVFAfterBurst":vf,"nativeAFAfterBurst":af,"nativeVFAfterOff":vfOff,"nativeAFAfterOff":afOff,
                "pending":try f.pendingCounts()])
            await f.c.shutdown()
        } catch { await f.c.shutdown();throw error }
    }

    @MainActor private final class Fixture {
        let dir:URL, files:[URL], c:PlaybackCoordinator, defaults:UserDefaults, suite:String
        var listener:Task<Void,Never>?, errors:[FlayerError.Category] = [], window:NSWindow?
        let gpu = ProcessInfo.processInfo.environment["FLAYER_FAST_OPERATIONS_GPU"] == "1"
        init() async throws {
            _ = NSApplication.shared
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-fast-operations-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            suite = "flayer.fast.tests."+UUID().uuidString;defaults = try #require(UserDefaults(suiteName:suite))
            files = [dir.appendingPathComponent("01 first.mp4"),dir.appendingPathComponent("02 last.mp4")]
            let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
            for (index,file) in files.enumerated() {
                let size = index == 0 ? "160x90":"224x126"
                #expect(try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","testsrc2=s=\(size):r=20:d=20","-f","lavfi","-i","sine=d=20","-c:v","libx264","-g","10","-c:a","aac",file.path]).status == 0)
            }
            var preferences = FlayerSystemCommandService.Preferences();preferences.preventScreensaver = false;preferences.similarFiles = .selected
            defaults.set(try JSONEncoder().encode(preferences),forKey:FlayerSystemCommandService.defaultsKey)
            c = PlaybackCoordinator(configuration:.init(softwareRendering:!gpu,audioEnabled:false,hardwareDecoding:gpu,persistHistory:false,
                playbackRangeStorageURL:dir.appendingPathComponent("03 ranges.json")),playlist:PlaylistStore(fileURL:dir.appendingPathComponent("04 playlist.json"),defaults:defaults),
                library:MediaLibrary(databaseURL:dir.appendingPathComponent("05 library.sqlite")),commandDefaults:defaults)
            if gpu {
                let w = NSWindow(contentRect:.init(x:60,y:60,width:640,height:360),styleMask:[.titled],backing:.buffered,defer:false)
                w.isReleasedWhenClosed = false;w.contentView = c.videoView;w.orderFront(nil);window = w
            }
            listener = Task { [weak self] in guard let self else { return };for await event in c.events { if case .error(let error) = event { errors.append(error.category) } } }
        }
        func finish() { listener?.cancel();window?.orderOut(nil);c.commandRuntime?.shutdown();c.close();c.library.close();defaults.removePersistentDomain(forName:suite);try? FileManager.default.removeItem(at:dir) }
        func field<T>(_ name:String,as type:T.Type) throws -> T {
            let value = try #require(Mirror(reflecting:c).children.first { $0.label == name }?.value,"Missing actual coordinator queue/token field \(name)")
            return try #require(value as? T,"Unexpected actual queue/token type \(name)")
        }
        func pendingCounts() throws -> [String:Int] {
            let commands:[UUID:Task<Void,Never>] = try field("commandTasks",as:[UUID:Task<Void,Never>].self)
            let open:Task<Void,Error>? = try field("openTask",as:Optional<Task<Void,Error>>.self)
            let runtime = try #require(c.commandRuntime)
            let runtimeTasks = try #require(Mirror(reflecting:runtime).children.first { $0.label == "tasks" }?.value as? [UUID:Task<Void,Never>])
            return ["coordinatorCommands":commands.count,"openTask":open == nil ? 0:1,"runtimeCommands":runtimeTasks.count,"legacyAdjustments":c.hasPendingLegacyAdjustments ? 1:0]
        }
        func waitIdle() async throws { try await wait { try self.pendingCounts().values.allSatisfy { $0 == 0 } } }
        func wait(_ predicate:() async throws ->Bool) async throws {
            for _ in 0..<1000 { if try await predicate() { return };try await Task.sleep(for:.milliseconds(10)) }
            throw MPVBackendError.timedOut
        }
        func assertNoUnexpectedEvents() throws { #expect(errors.filter { $0 != .cancelled }.isEmpty,"Unexpected actual error categories: \(errors)") }
        func write(_ name:String,_ values:[String:Any]) throws {
            guard let root = ProcessInfo.processInfo.environment["FLAYER_FAST_OPERATIONS_RESULT_DIR"] else { return }
            var object = values;object["renderer"] = gpu ? "openGL":"software";object["gpuCovered"] = gpu
            object["eventErrorCategories"] = errors.map(\.rawValue)
            let binary = try #require(Bundle(for:BundleToken.self).executableURL)
            object["testBinarySHA256"] = SHA256.hash(data:try Data(contentsOf:binary)).map { String(format:"%02x",$0) }.joined()
            try JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:root).appendingPathComponent(name),options:.withoutOverwriting)
        }
        private final class BundleToken:NSObject {}
    }
}
