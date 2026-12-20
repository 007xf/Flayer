import Foundation
import ImageIO
import Testing
@testable import Flayer

@Suite("Original range commands use typed values and native playback", .serialized)
@MainActor
struct PlaybackRangeCommandTests {
    @Test func originalSkipLeavesPersistTypedSettingsAndCoordinatorActuallySkips() async throws {
        // 112 s at 2 frames per second with a key frame every second: cheap to
        // encode, and every seek target is a key frame.
        let f = try await fixture(duration: 112, rate: 2, keyFrameInterval: 2)
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            try await c.open(.init(source: .url(f.movie), autoplay: false))
            let runtime = try #require(c.commandRuntime)
            let ranges = installPersistentRanges(in: f)
            #expect(runtime.state(of: leaf("101_0_9_8_0"))?.isChecked == false)
            #expect(runtime.state(of: leaf("101_0_9_8_1"))?.isEnabled == false)
            c.perform(leaf("101_0_9_8_0"))
            #expect(ranges.settings().enabled && runtime.lastError == nil)
            #expect(runtime.state(of: leaf("101_0_9_8_0"))?.isChecked == true)

            var requests: [CommandInputPurpose] = []
            runtime.inputHandler = { request in
                requests.append(request.purpose)
                switch request.purpose {
                case .introSeconds:
                    #expect(request.currentNumber == 0)
                    return .number(40)
                case .outroSeconds:
                    #expect(request.currentNumber == 0 && request.rangeSettings?.introSeconds == 40)
                    return .number(30)
                case .skipSettings:
                    var updated = try #require(request.rangeSettings)
                    #expect(updated.enabled && updated.introSeconds == 40 && updated.outroSeconds == 30)
                    updated.ranges = [.init(start: 41, end: 81)]
                    return .ranges(updated)
                default: Issue.record("Unexpected input purpose"); return nil
                }
            }
            c.perform(leaf("101_0_9_8_1")); try await wait("intro seconds saved") { ranges.settings().introSeconds == 40 }
            c.perform(leaf("101_0_9_8_2")); try await wait("outro seconds saved") { ranges.settings().outroSeconds == 30 }
            c.perform(leaf("101_0_9_8_5")); try await wait("skip ranges saved") { ranges.settings().ranges.count == 1 }
            #expect(requests == [.introSeconds, .outroSeconds, .skipSettings] && runtime.lastError == nil)
            let restored = PlaybackRangeController(owner: c, storageURL: f.storage)
            #expect(restored.settings() == ranges.settings())
            let generation = c.generation
            c.play()
            // Exercise the coordinator's production update hook, with no test ticker.
            // The skip windows are tens of seconds wide and only a second of real
            // playback lies between them, so a busy main actor cannot make playback
            // run past a window unobserved.
            try await wait("intro, range and outro skipped, playback ended", observed: {
                "phase=\(c.model.phase) automaticSeekCount=\(ranges.automaticSeekCount) position=\(c.model.position)"
            }) { c.model.phase == .ended && ranges.automaticSeekCount == 3 }
            let core = try #require(c.mpv)
            #expect((await core.playbackSnapshot()).state == .ended)
            #expect(ranges.lastSkipTarget == 112 && c.generation == generation)
            #expect(try Data(contentsOf: f.movie) == f.originalMedia)
            await c.shutdown(); f.library.close()
        } catch { await c.shutdown(); f.library.close(); throw error }
    }

    @Test func chooserCancellationInvalidValuesAndSourceReplacementLeaveStoredRulesUnchanged() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            try await c.open(.init(source: .url(f.movie), autoplay: false))
            let runtime = try #require(c.commandRuntime), ranges = installPersistentRanges(in: f)
            let settings = PlaybackRangeSettings(enabled: true, introSeconds: 0.4, outroSeconds: 0.3)
            let preset = PlaybackABPreset(title: "Existing", start: 0.5, end: 1.5)
            try ranges.updateSettings(settings); try ranges.replaceABPresets([preset])
            let bytes = try Data(contentsOf: f.storage), revision = ranges.revision
            var requests: [CommandInputPurpose] = []
            runtime.inputHandler = { request in requests.append(request.purpose); return nil }
            for key in ["101_0_9_8_1", "101_0_9_8_2", "101_0_9_8_5", "101_0_9_10_17"] {
                let count = requests.count
                c.perform(leaf(key)); try await wait("chooser asked \(key)") { requests.count == count + 1 }
                #expect(ranges.settings() == settings && ranges.presets() == [preset])
                #expect(ranges.revision == revision && runtime.lastError == nil)
                #expect(try Data(contentsOf: f.storage) == bytes)
            }
            #expect(requests == [.introSeconds, .outroSeconds, .skipSettings, .editABPresets])
            for invalid in [CommandInputValue.number(-1), .number(.nan), .text("2")] {
                runtime.inputHandler = { _ in invalid }
                c.perform(leaf("101_0_9_8_1")); try await wait("invalid value rejected") { runtime.lastError != nil }
                #expect(ranges.settings() == settings && ranges.revision == revision)
            }
            runtime.inputHandler = { _ in .ranges(.init(enabled: true, introSeconds: 2, outroSeconds: 2)) }
            c.perform(leaf("101_0_9_8_5")); try await wait("invalid ranges rejected") { runtime.lastError != nil }
            #expect(try Data(contentsOf: f.storage) == bytes)

            var pending: CheckedContinuation<CommandInputValue?, Never>?
            runtime.inputHandler = { _ in await withCheckedContinuation { pending = $0 } }
            c.perform(leaf("101_0_9_8_5")); try await wait("range chooser pending") { pending != nil }
            let previousGeneration = c.generation
            try await c.open(.init(source: .url(f.movie), autoplay: false))
            #expect(c.generation != previousGeneration)
            pending?.resume(returning: .ranges(.init(enabled: true, introSeconds: 1.2))); pending = nil
            // A new actor turn lets the resumed command check the generation token.
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(ranges.revision == revision && ranges.settings() == settings)
            #expect(ranges.presets() == [preset] && runtime.lastError == nil)
            #expect(try Data(contentsOf: f.storage) == bytes)
            await c.shutdown(); f.library.close()
        } catch { await c.shutdown(); f.library.close(); throw error }
    }

    @Test func originalBatchEditorAndABMarksSaveApplyAndCancelReachNativeProperties() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            try await c.open(.init(source: .url(f.movie), autoplay: false))
            let runtime = try #require(c.commandRuntime), ranges = installPersistentRanges(in: f)
            let first = PlaybackABPreset(title: "First", start: 0.75, end: 1.25)
            let second = PlaybackABPreset(title: "Second", start: 2, end: 2.75)
            runtime.inputHandler = { request in
                #expect(request.purpose == .editABPresets && request.abPresets.isEmpty)
                return .abPresets([first, second])
            }
            c.perform(leaf("101_0_9_10_17")); try await wait("batch edit") { ranges.presets() == [first, second] }
            let bytes = try Data(contentsOf: f.storage), revision = ranges.revision
            runtime.inputHandler = { _ in .abPresets([first, first]) }
            c.perform(leaf("101_0_9_10_17")); try await wait("invalid batch") { runtime.lastError != nil }
            #expect(ranges.revision == revision && ranges.presets() == [first, second])
            #expect(try Data(contentsOf: f.storage) == bytes)

            let core = try #require(c.mpv)
            c.seek(.absolute(0.5)); try await wait("seek A") { abs(c.model.position - 0.5) < 0.02 }
            c.perform(leaf("101_0_9_10_0")); try await wait("mark A") { c.model.abLoop.start != nil }
            #expect(try await core.propertyDouble("ab-loop-a") == 0.5)
            #expect(try await core.propertyString("ab-loop-b") == "no")
            c.seek(.absolute(1.5)); try await wait("seek B") { abs(c.model.position - 1.5) < 0.02 }
            // The updated position came from applyMPV, so this checks that the
            // pending A marker survived a real native-to-model update.
            #expect(c.model.abLoop == .init(start: 0.5, end: nil))
            #expect(try await core.propertyDouble("ab-loop-a") == 0.5)
            c.perform(leaf("101_0_9_10_5")); try await wait("mark B") { c.model.abLoop.end != nil }
            let markedLoop = c.model.abLoop
            runtime.inputHandler = { request in
                #expect(request.purpose == .saveABPreset && request.abPresets == [first, second])
                return .text("Marked scene")
            }
            c.perform(.init(rawValue: "flayer.ab.save")); try await wait("save marked loop") { ranges.presets().count == 3 }
            let saved = try #require(ranges.presets().last)
            #expect(saved.title == "Marked scene" && saved.start == markedLoop.start && saved.end == markedLoop.end)
            #expect(PlaybackRangeController(owner: c, storageURL: f.storage).presets() == ranges.presets())

            var cancelled = 0
            runtime.inputHandler = { _ in cancelled += 1; return nil }
            for id in ["flayer.ab.save", "flayer.ab.apply"] {
                let count = cancelled, before = ranges.revision
                c.perform(.init(rawValue: id)); try await wait("cancelled chooser \(id)") { cancelled == count + 1 }
                #expect(ranges.revision == before && c.model.abLoop == markedLoop)
            }
            runtime.inputHandler = { _ in .abPresetID(UUID()) }
            c.perform(.init(rawValue: "flayer.ab.apply")); try await wait("stale preset rejected") { runtime.lastError != nil }
            #expect(c.model.abLoop == markedLoop && ranges.presets().count == 3)
            runtime.inputHandler = { request in
                #expect(request.purpose == .applyABPreset && request.abPresets.contains(first))
                return .abPresetID(first.id)
            }
            c.perform(.init(rawValue: "flayer.ab.apply"))
            try await wait("apply saved loop") { c.model.abLoop == .init(start: first.start, end: first.end) }
            #expect(try await core.propertyDouble("ab-loop-a") == first.start)
            #expect(try await core.propertyDouble("ab-loop-b") == first.end)
            c.perform(leaf("101_0_9_10_14")); try await wait("cancel active loop") { c.model.abLoop == .init() }
            #expect(try await core.propertyString("ab-loop-a") == "no")
            #expect(try await core.propertyString("ab-loop-b") == "no")
            c.perform(leaf("101_0_9_10_14")); try await wait("restore cancelled loop") { c.model.abLoop == .init(start: first.start, end: first.end) }
            c.perform(leaf("101_0_9_10_1")); try await wait("clear A only") { c.model.abLoop == .init(start: nil, end: first.end) }
            #expect(try await core.propertyString("ab-loop-a") == "no")
            #expect(try await core.propertyDouble("ab-loop-b") == first.end)
            c.seek(.absolute(2)); try await wait("native update with only B marked") { abs(c.model.position - 2) < 0.02 }
            #expect(c.model.abLoop == .init(start: nil, end: first.end))
            c.perform(leaf("101_0_9_10_6")); try await wait("clear B only") { c.model.abLoop == .init() }
            #expect(try await core.propertyString("ab-loop-b") == "no")
            #expect(ranges.presets().count == 3 && runtime.lastError == nil)
            #expect(try Data(contentsOf: f.movie) == f.originalMedia)
            await c.shutdown(); f.library.close()
        } catch { await c.shutdown(); f.library.close(); throw error }
    }

    @Test func signedDirectMediaCanPlayButOriginalRangeCommandsCannotPersistItsURL() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        let server = try await localHTTPServer(in: f.folder, movie: f.movie)
        defer { server.process.terminate(); server.process.waitUntilExit() }
        do {
            let signed = try #require(URL(string: "http://127.0.0.1:\(server.port)/private.mp4?token=range-command-secret&expires=9999999999"))
            try await c.open(.init(source: .url(signed), autoplay: false))
            #expect(c.model.media != nil && c.model.capabilities.canSeek)
            let originalSource = try #require(c.originalSource)
            #expect(originalSource.url == signed && MediaPersistence.source(originalSource) == nil)
            let runtime = try #require(c.commandRuntime), ranges = installPersistentRanges(in: f)
            c.perform(leaf("101_0_9_8_0"))
            #expect(runtime.lastError != nil && ranges.revision == 0)
            runtime.inputHandler = { request in
                switch request.purpose {
                case .introSeconds: return .number(0.4)
                case .outroSeconds: return .number(0.3)
                case .skipSettings: return .ranges(.init(enabled: true, introSeconds: 0.5))
                case .editABPresets: return .abPresets([.init(title: "Private", start: 0.5, end: 1)])
                default: Issue.record("Unexpected input purpose"); return nil
                }
            }
            for key in ["101_0_9_8_1", "101_0_9_8_2", "101_0_9_8_5", "101_0_9_10_17"] {
                c.perform(leaf(key)); try await wait("signed source rejected \(key)") { runtime.lastError != nil }
                #expect(ranges.revision == 0 && !ranges.settings().enabled && ranges.presets().isEmpty)
            }
            c.setABLoop(.init(start: 0.5, end: 1))
            try await wait("signed source A-B loop applied") { c.model.abLoop.end == 1 }
            runtime.inputHandler = { _ in .text("Cannot persist signed source") }
            c.perform(.init(rawValue: "flayer.ab.save")); try await wait("signed source preset rejected") { runtime.lastError != nil }
            #expect(ranges.revision == 0 && !FileManager.default.fileExists(atPath: f.storage.path))
            #expect(!FileManager.default.fileExists(atPath: f.storage.deletingLastPathComponent().path))
            #expect(try Data(contentsOf: f.movie) == f.originalMedia)
            await c.shutdown(); f.library.close()
        } catch { await c.shutdown(); f.library.close(); throw error }
    }

    @Test func frameExportJobIsProtectedFromAutomaticSkipEvenWhenNotRecording() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            try await c.open(.init(source: .url(f.movie), autoplay: false))
            let ranges = installPersistentRanges(in: f)
            try ranges.updateSettings(.init(enabled: true, introSeconds: 0.6))
            let folder = f.folder.appendingPathComponent("03 exported frames")
            let exporting = Task { try await c.captureService.exportFrames(.init(destinationFolder: folder, times: [0.2, 1, 2, 3])) }
            try await wait("frame export job started") { c.captureService.hasActiveJobs }
            #expect(!c.captureService.isRecording)
            // Evaluate the playing-state branch before the export can finish.
            c.model.phase = .playing
            #expect(ranges.onPlaybackUpdate() == nil && ranges.automaticSeekCount == 0)
            c.model.phase = .paused
            let files = try await exporting.value
            #expect(files.count == 4 && !c.captureService.hasActiveJobs)
            for file in files { #expect(CGImageSourceCreateWithURL(file as CFURL, nil) != nil) }
            #expect(ranges.automaticSeekCount == 0)
            await c.shutdown(); f.library.close()
        } catch { await c.shutdown(); f.library.close(); throw error }
    }

    private struct Fixture {
        let folder: URL, movie: URL, storage: URL
        let originalMedia: Data
        let controller: PlaybackCoordinator, library: MediaLibrary
    }
    private func fixture(duration: Int = 4, rate: Int = 20, keyFrameInterval: Int? = nil) async throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-range-commands-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let movie = folder.appendingPathComponent("01 private identity source.mp4")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let keyFrames = keyFrameInterval.map { ["-g", String($0)] } ?? []
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=\(duration):size=160x120:rate=\(rate)", "-c:v", "libx264", "-preset", "ultrafast"] + keyFrames + ["-movflags", "+faststart", movie.path])
        try #require(result.status == 0)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false), playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        return .init(folder: folder, movie: movie, storage: folder.appendingPathComponent("02 private rules/01 ranges.json"), originalMedia: try Data(contentsOf: movie), controller: c, library: library)
    }
    private func installPersistentRanges(in fixture: Fixture) -> PlaybackRangeController {
        let ranges = PlaybackRangeController(owner: fixture.controller, storageURL: fixture.storage)
        fixture.controller.playbackRanges = ranges
        fixture.controller.commandRuntime?.rangeServices = ranges
        return ranges
    }
    private func leaf(_ originalKey: String) -> FlayerCommandID { .init(rawValue: "flayer.menu." + originalKey) }
    /// Waits for `condition` until a fixed deadline. A timeout names the step and,
    /// when given, the observed state, so a failure says which wait ran out.
    private func wait(_ step: String, observed: (() -> String)? = nil, _ condition: () -> Bool) async throws {
        for _ in 0..<1200 { if condition() { return }; try await Task.sleep(nanoseconds: 5_000_000) }
        let state = observed.map { "; observed " + $0() } ?? ""
        throw FlayerError(category: .internalError, message: "Range command timed out: " + step + state)
    }

    /// A loopback-only fixture with range support. It never logs requested URLs.
    private func localHTTPServer(in folder: URL, movie: URL) async throws -> (process: Process, port: Int) {
        let script = folder.appendingPathComponent("04 local HTTP fixture.py")
        let portFile = folder.appendingPathComponent("05 ephemeral port.txt")
        let source = #"""
        import http.server, pathlib, re, sys
        media = pathlib.Path(sys.argv[1]).read_bytes()
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                start, end = 0, len(media) - 1
                requested = self.headers.get('Range', '')
                match = re.fullmatch(r'bytes=(\d+)-(\d*)', requested)
                if match:
                    start = int(match.group(1))
                    if match.group(2): end = min(end, int(match.group(2)))
                if start >= len(media) or end < start:
                    self.send_response(416); self.end_headers(); return
                self.send_response(206 if match else 200)
                self.send_header('Content-Type', 'video/mp4')
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('Content-Length', str(end-start+1))
                if match: self.send_header('Content-Range', f'bytes {start}-{end}/{len(media)}')
                self.end_headers()
                try: self.wfile.write(media[start:end+1])
                except (BrokenPipeError, ConnectionResetError): pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 24910 if __import__('os').environ.get('FLAYER_TEST_BOUNDED_RELAYS') == '1' else 0), Handler)
        # The port file appears only once it is complete: the test waits for the file, then reads it.
        ready = pathlib.Path(sys.argv[2]); pending = ready.with_name(ready.name + '.part')
        pending.write_text(str(server.server_port)); pending.replace(ready)
        server.serve_forever()
        """#
        try source.write(to: script, atomically: true, encoding: .utf8)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, movie.path, portFile.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            try await wait("HTTP fixture ready") { !process.isRunning || FileManager.default.fileExists(atPath: portFile.path) }
            try #require(process.isRunning)
            let port = try #require(Int(try String(contentsOf: portFile, encoding: .utf8)))
            return (process, port)
        } catch { if process.isRunning { process.terminate() }; process.waitUntilExit(); throw error }
    }
}
