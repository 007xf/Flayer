import AppKit
import Testing
@testable import Flayer

@Suite("System command effects use isolated state and safe power execution", .serialized)
@MainActor struct CommandCatalogSystemNativeTests {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test func completionAndPowerChoicesNeverRequireRealSystemPower() async throws {
        let f = try Fixture(); defer { f.finish() }
        var executed: [FlayerSystemCommandService.TimedAction] = []
        var confirmed: [FlayerSystemCommandService.TimedAction] = []
        f.system.powerExecutor = { executed.append($0) }
        f.system.powerConfirmation = { action, reason in confirmed.append(action); #expect(!reason.isEmpty); return false }
        f.system.runPower(.sleep, reason: "测试取消")
        f.system.runPower(.shutdown, reason: "测试取消")
        #expect(confirmed == [.sleep,.shutdown] && executed.isEmpty)
        f.system.powerConfirmation = { action, _ in confirmed.append(action); return true }
        for action in [FlayerSystemCommandService.TimedAction.exit,.sleep,.shutdown] { f.system.runPower(action, reason: "测试执行器") }
        #expect(executed == [.exit,.sleep,.shutdown])
        var terminated = 0; f.system.terminate = { terminated += 1 }
        for record in f.records("system.powerAction") {
            f.run(record); #expect(f.system.preferences.powerAction.rawValue == record.action?.parameter)
        }
        for record in f.records("system.finish") where record.action?.parameter != "cycle" {
            f.system.update { $0.finishAction = .none }
            f.run(record)
            let expected = try #require(record.action?.parameter)
            #expect(f.system.preferences.finishAction.rawValue == expected)
            let all = expected.hasSuffix("All")
            if all { #expect(!f.system.playbackFinished(queueFinished: false)) }
            #expect(f.system.playbackFinished(queueFinished: true))
            f.run(record); #expect(f.system.preferences.finishAction == .none)
        }
        #expect(terminated == 2)
        let cycle = try #require(f.records("system.finish").first { $0.action?.parameter == "cycle" })
        let order: [FlayerSystemCommandService.FinishAction] = [.exitAfterCurrent,.exitAfterAll,.powerAfterCurrent,.powerAfterAll,.none]
        for expected in order { f.run(cycle); #expect(f.system.preferences.finishAction == expected) }
        #expect(f.errors.isEmpty)
    }

    @Test func preferenceLeavesRoundTripAllParametersAndPersistToTheirOwnSuite() async throws {
        let f = try Fixture(); defer { f.finish() }
        for (name, read) in [
            ("system.skipChapters", { f.system.preferences.skipChapters }),
            ("system.closeAtEnd", { f.system.preferences.closeAtEnd }),
            ("system.screensaver", { f.system.preferences.preventScreensaver }),
            ("system.rememberFinish", { f.system.preferences.rememberFinishAction })] {
            for record in f.records(name) {
                let before = read(); f.run(record); #expect(read() != before)
                #expect(f.runtime.state(of: .init(rawValue: record.id))?.isChecked == !before)
                f.run(record); #expect(read() == before)
            }
        }
        for record in f.records("system.similarFiles") {
            f.run(record)
            #expect(f.system.preferences.similarFiles.rawValue == record.action?.parameter)
            #expect(f.c.configuration.similarFiles == f.system.preferences.similarFiles)
        }
        for record in f.records("system.captureOption") {
            func value() -> Bool {
                switch record.action?.parameter {
                case "dateTime": return f.system.preferences.imageNameDateTime
                case "playbackTime": return f.system.preferences.imageNamePlaybackTime
                case "subtitles": return f.system.preferences.imageIncludeSubtitles
                default: return f.system.preferences.imageCorrectAspect
                }
            }
            let before = value(); f.run(record); #expect(value() != before); f.run(record); #expect(value() == before)
        }
        let persisted = try #require(f.defaults.data(forKey: FlayerSystemCommandService.defaultsKey))
        #expect(try JSONDecoder().decode(FlayerSystemCommandService.Preferences.self, from: persisted) == f.system.preferences)
        #expect(f.errors.isEmpty)
    }

    @Test func actualAudioEOFDispatchesCurrentAndWholeQueueCompletionWithoutRealPower() async throws {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        for mode in [FlayerSystemCommandService.FinishAction.exitAfterCurrent,.exitAfterAll,.powerAfterCurrent,.powerAfterAll] {
            let f = try Fixture()
            do {
                let first = f.dir.appendingPathComponent("01 tone.wav"), second = f.dir.appendingPathComponent("02 tone.wav")
                #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=frequency=500:duration=0.35",first.path]).status == 0)
                try FileManager.default.copyItem(at: first, to: second)
                var exits = 0, power: [FlayerSystemCommandService.TimedAction] = []
                f.system.terminate = { exits += 1 }
                f.system.powerExecutor = { power.append($0) }
                f.system.powerConfirmation = { _, _ in true }
                let command = try #require(f.records("system.finish").first { $0.action?.parameter == mode.rawValue })
                f.run(command)
                try await f.c.open(.init(source: .files([first,second]), autoplay: true, enginePreference: .mpv))
                try await f.wait { exits + power.count == 1 }
                #expect(f.c.playlist.currentIndex == (mode == .exitAfterAll || mode == .powerAfterAll ? 1 : 0))
                #expect(mode == .exitAfterCurrent || mode == .exitAfterAll ? exits == 1 && power.isEmpty : exits == 0 && power == [.sleep])
                #expect(f.errors.isEmpty)
                await f.c.shutdown(); f.finish()
            } catch { await f.c.shutdown(); f.finish(); throw error }
        }
    }

    @Test func timersAndCaptureChooserParametersAreRealAndCancellationPreservesThem() async throws {
        let f = try Fixture(); defer { f.finish() }
        for record in f.records("system.captureFolder").filter({ $0.action?.parameter?.hasSuffix(":choose") == true }) {
            let prefix = try #require(record.action?.parameter?.split(separator: ":").first)
            let kind = try #require(FlayerSystemCommandService.CaptureKind(rawValue: String(prefix)))
            let target = f.dir.appendingPathComponent(String(prefix), isDirectory: true); try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            f.runtime.inputHandler = { request in #expect(request.purpose == .chooseFolder); return .urls([target]) }
            f.run(record); try await f.wait { f.system.captureFolder(kind) == target }
            f.runtime.inputHandler = { _ in nil }; f.run(record)
            await Task.yield(); #expect(f.system.captureFolder(kind) == target)
        }
        for record in f.records("system.captureFolder").filter({ $0.action?.parameter?.hasSuffix(":playFolder") == true }) {
            f.run(record); #expect(f.runtime.state(of: .init(rawValue: record.id))?.isChecked == true)
            f.run(record); #expect(f.runtime.state(of: .init(rawValue: record.id))?.isChecked == false)
        }
        let future = Date().addingTimeInterval(86400)
        let settings = try #require(f.records("system.timer").first { $0.action?.parameter == "settings" })
        f.runtime.inputHandler = { request in #expect(request.purpose == .shutdownTask); return .shutdownTask(.init(mode: .at, date: future, minutes: 17, action: .sleep)) }
        f.run(settings); try await f.wait { f.system.preferences.timerAtEnabled }
        #expect(f.system.preferences.timerAt == future && f.system.preferences.timedAction == .sleep)
        for record in f.records("system.timer") where record.action?.parameter != "settings" {
            let at = record.action?.parameter == "at"
            if at { f.system.setTimer(at: future, enabled: false, action: .sleep) }
            else { f.system.setIdle(minutes: 17, enabled: false, action: .sleep) }
            f.run(record)
            #expect(at ? f.system.preferences.timerAtEnabled : f.system.preferences.idleEnabled)
            f.run(record)
            #expect(at ? !f.system.preferences.timerAtEnabled : !f.system.preferences.idleEnabled)
        }
        f.system.setTimer(at: nil, enabled: false, action: .exit); f.system.setIdle(minutes: 17, enabled: false, action: .exit)
        #expect(f.errors.isEmpty)
    }

    @Test func replacingAServiceDoesNotRetainItsObservationOrTimer() throws {
        let f = try Fixture(); defer { f.finish() }
        weak var weakService: FlayerSystemCommandService?
        do {
            let old = FlayerSystemCommandService(coordinator: f.c, defaults: f.defaults)
            old.setTimer(at: Date().addingTimeInterval(86400), enabled: true, action: .sleep)
            weakService = old
        }
        #expect(weakService == nil, "Observation must not retain a service across a suspended continuation")
    }

    @Test func screenSaverToggleCreatesAndReleasesTheRealIOPMAssertion() async throws {
        let f = try Fixture(); defer { f.finish() }
        f.system.assertionLabel = "Flayer-QA-" + UUID().uuidString
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), movie = f.dir.appendingPathComponent("video.mp4")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=s=160x120:r=10:d=5","-c:v","libx264",movie.path]).status == 0)
        func ownAssertionCount() async throws -> Int {
            let result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/pmset"), arguments: ["-g","assertions"])
            #expect(result.status == 0)
            let pid = String(ProcessInfo.processInfo.processIdentifier)
            return String(decoding: result.stdout, as: UTF8.self).components(separatedBy: .newlines)
                .filter { $0.contains("pid " + pid + "(") && $0.contains("PreventUserIdleDisplaySleep") && $0.contains(f.system.assertionLabel) }.count
        }
        let before = try await ownAssertionCount()
        let command = try #require(f.records("system.screensaver").first)
        f.run(command)
        try await f.c.open(.init(source: .url(movie), autoplay: true, enginePreference: .mpv))
        try await f.wait { f.system.isPreventingScreensaver }
        #expect(try await ownAssertionCount() == before + 1)
        f.run(command); try await f.wait { !f.system.isPreventingScreensaver }
        #expect(try await ownAssertionCount() == before)
        #expect(f.errors.isEmpty)
        await f.c.shutdown()
    }

    @Test(.enabled(if: enabled))
    func preloadActuallyProvidesTheNextFileToTheNativePlaylist() async throws {
        let f = try Fixture(); defer { f.finish() }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), first = f.dir.appendingPathComponent("01 source.wav"), second = f.dir.appendingPathComponent("02 source.wav")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=duration=2",first.path]).status == 0)
        try FileManager.default.copyItem(at: first, to: second)
        do {
            try await f.c.open(.init(source: .files([first,second]), autoplay: false, enginePreference: .mpv))
            let core = try #require(f.c.mpv)
            let command = try #require(f.records("system.seamless").first { $0.action?.parameter == "preload" })
            f.run(command)
            for _ in 0..<300 {
                if (try await core.propertyDouble("playlist-count") ?? 0) == 2 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let count = try await core.propertyDouble("playlist-count")
            #expect(try await core.propertyString("prefetch-playlist") == "yes")
            #expect(count == 2, "Setting prefetch-playlist alone cannot preload the next file when the native queue contains only the current item")
            #expect(f.errors.isEmpty)
            await f.c.shutdown()
        } catch { await f.c.shutdown(); throw error }
    }

    /// The automatic advance must switch mpv onto the entry it prefetched (same
    /// native playlist entry id, mpv's own "Using prefetched" log line) instead of
    /// stopping and reopening, and mpv must never advance before the coordinator.
    @Test(.enabled(if: enabled))
    func endOfFileAdoptsThePreloadedEntryAndMPVReusesItsPrefetch() async throws {
        let f = try Fixture(); defer { f.finish() }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), first = f.dir.appendingPathComponent("01 source.wav"), second = f.dir.appendingPathComponent("02 source.wav")
        let log = f.dir.appendingPathComponent("mpv.log")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=duration=1",first.path]).status == 0)
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=duration=3",second.path]).status == 0)
        do {
            try await f.c.open(.init(source: .files([first,second]), autoplay: false, enginePreference: .mpv))
            let core = try #require(f.c.mpv)
            try await core.setProperty("log-file", string: log.path)
            f.run(try #require(f.records("system.seamless").first { $0.action?.parameter == "preload" }))
            for _ in 0..<300 {
                if (try await core.propertyDouble("playlist-count") ?? 0) == 2 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(try await core.propertyString("playlist/1/filename") == second.path)
            let preloadedID = try #require(try await core.propertyDouble("playlist/1/id"))
            #expect(try await core.propertyString("path") == first.path, "mpv must not move to the preloaded entry by itself")
            f.c.play()
            var adopted = false
            for _ in 0..<800 {
                if f.c.originalSource?.url == second, f.c.model.phase == .playing,
                   (try await core.propertyDouble("playlist-count")) == 1 { adopted = true; break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(adopted, "The coordinator advanced to the second file and dropped the finished entry")
            #expect(try await core.propertyString("path") == second.path)
            // keep-open paused the finished file; that pause must not carry into the adopted entry.
            var advanced = false
            for _ in 0..<200 where !advanced {
                advanced = (try await core.propertyDouble("time-pos") ?? 0) > 0.5 && f.c.model.position > 0.5
                if !advanced { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            #expect(advanced, "The adopted file must actually play, not sit paused while reported as playing")
            #expect(try await core.propertyString("pause") == "no")
            #expect(try await core.propertyDouble("playlist/0/id") == preloadedID, "A stop + replace would create a new native entry")
            #expect(f.c.playlist.currentIndex == 1)
            try await core.setProperty("log-file", string: "")
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            #expect(text.contains("Prefetching: " + second.path))
            #expect(text.contains("Using prefetched/prefetching URL."))
            #expect(f.errors.isEmpty)
            await f.c.shutdown()
        } catch { await f.c.shutdown(); throw error }
    }

    /// All three 无缝播放 parameters: preload queues the next file natively, none
    /// drops it and turns prefetch off, combine opens one native EDL timeline.
    @Test(.enabled(if: enabled))
    func seamlessParametersReachTheNativeQueueAndTimeline() async throws {
        let f = try Fixture(); defer { f.finish() }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), first = f.dir.appendingPathComponent("01 source.wav"), second = f.dir.appendingPathComponent("02 source.wav")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","sine=duration=1",first.path]).status == 0)
        try FileManager.default.copyItem(at: first, to: second)
        let records = f.records("system.seamless")
        let preload = try #require(records.first { $0.action?.parameter == "preload" })
        let none = try #require(records.first { $0.action?.parameter == "none" })
        let combine = try #require(records.first { $0.action?.parameter == "combine" })
        do {
            try await f.c.open(.init(source: .files([first,second]), autoplay: false, enginePreference: .mpv))
            let core = try #require(f.c.mpv)
            func playlistCount() async throws -> Double? { try await core.propertyDouble("playlist-count") }
            f.run(preload)
            for _ in 0..<300 where try await playlistCount() != 2 { try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(try await playlistCount() == 2)
            f.run(none)
            for _ in 0..<300 where try await playlistCount() != 1 { try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(try await playlistCount() == 1)
            #expect(try await core.propertyString("prefetch-playlist") == "no")
            #expect(try await core.propertyString("path") == first.path)
            #expect(f.system.preferences.seamless == .none)
            f.run(combine)
            // The timeline is committed only after its open finishes, after originalSource turns virtual.
            try await f.wait { f.c.timeline.current != nil && f.c.originalSource?.kind == .virtual }
            for _ in 0..<300 where (await core.playbackSnapshot()).duration < 1.9 { try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(f.c.timeline.current?.segments.map(\.source.lastPathComponent) == ["01 source.wav", "02 source.wav"])
            #expect(abs((await core.playbackSnapshot()).duration - 2) < 0.05)
            #expect(try await playlistCount() == 1)
            #expect(f.system.preferences.seamless == .combine)
            #expect(f.errors.isEmpty)
            await f.c.shutdown()
        } catch { await f.c.shutdown(); throw error }
    }

    @MainActor private final class Fixture {
        let dir: URL, defaults: UserDefaults, suite: String
        let c: PlaybackCoordinator, runtime: CommandCatalogRuntime, system: FlayerSystemCommandService
        var errors: [String] = []
        private var listener: Task<Void,Never>?
        init() throws {
            _ = NSApplication.shared
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-system-acceptance-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            suite = "flayer.system.tests." + UUID().uuidString; defaults = UserDefaults(suiteName: suite)!
            var preferences = FlayerSystemCommandService.Preferences(); preferences.preventScreensaver = false; preferences.similarFiles = .selected
            defaults.set(try JSONEncoder().encode(preferences), forKey: FlayerSystemCommandService.defaultsKey)
            c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults),
                library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
            runtime = try #require(c.commandRuntime); system = try #require(runtime.systemService)
            system.powerExecutor = { _ in Issue.record("No power executor should run in this fixture") }
            system.powerConfirmation = { _, _ in false }
            let events = c.events
            listener = Task { [weak self] in for await event in events { if case .error(let e) = event { self?.errors.append(e.message) } } }
        }
        func records(_ name: String) -> [CommandCatalog.Record] { runtime.catalog.records.filter { $0.action?.name == name } }
        func run(_ record: CommandCatalog.Record) {
            #expect(runtime.state(of: .init(rawValue: record.id))?.isEnabled == true, "Disabled \(record.id)")
            #expect(runtime.perform(.init(rawValue: record.id)))
        }
        func wait(_ predicate: () -> Bool) async throws {
            for _ in 0..<300 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }; throw MPVBackendError.timedOut
        }
        func finish() { listener?.cancel(); runtime.shutdown(); c.close(); c.library.close(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
    }
}
