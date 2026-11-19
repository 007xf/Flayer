import AppKit
import Foundation
import Testing
@testable import Flayer

/// What the runtime this test runs on answers about the surround filters. libavfilter is loaded by libmpv, which is not loaded until the
/// first core exists, so the answer is asked after loading libmpv the way `MPVBackend` does (nothing is played, no core is created).
enum SurroundRuntime {
    private static let loaded: Bool = {
        for path in MPVBackend.defaultLibraryCandidates where FileManager.default.fileExists(atPath: path) {
            if dlopen(path, RTLD_LAZY) != nil { return true }
        }
        return false
    }()

    static func has(_ filter: String) -> Bool { loaded && MPVBackend.lavfiFilterAvailable(filter) == true }
    static let sofalizer: Bool = has("sofalizer")
    static let headphoneFallback: Bool = has("headphone") && has("amovie") && has("aresample")
    /// The folder `FLAYER_AUDIO_DATA_DIR` names, when it holds the SOFA file.
    static let sofaFolder: URL? = {
        guard let dir = AudioDataLocator.directory(environment: ProcessInfo.processInfo.environment, resourceURL: nil),
              AudioDataValidation.isSOFAFile(AudioDataLocator.sofaFile(in: dir)) else { return nil }
        return dir
    }()
    /// The tests that need the real `sofalizer` filter and the real data file.
    static let sofaTestsCanRun = AudioTestSupport.nativeAvailable && sofalizer && sofaFolder != nil
    static let fallbackTestsCanRun = AudioTestSupport.nativeAvailable && headphoneFallback
}

/// The surround provider on the real libmpv: the `headphone` fallback with synthetic impulse responses (this runtime has no `sofalizer`),
/// the escaping of a path on its way to a filter, the recovery from a graph the runtime refuses, and the `sofalizer` path, which runs only
/// where the runtime and the data file exist. libmpv writes PCM to a scratch file or plays to its silent `null` output; nothing is audible.
@MainActor
@Suite("Audio surround on libmpv", .serialized)
struct AudioSurroundNativeTests {
    typealias Layout = AudioTestSupport.Layout
    private typealias R = AudioEffectRecipes

    // MARK: Synthetic data

    /// A stereo 48 kHz float WAV of a few taps: `left[n] = amplitude` at sample n, likewise `right`.
    private func makeHRIR(in folder: URL, name: String, left: [Int: Double], right: [Int: Double]) async throws -> URL {
        func expression(_ taps: [Int: Double]) -> String {
            taps.isEmpty ? "0" : taps.sorted { $0.key < $1.key }.map { "if(eq(n,\($0.key)),\($0.value),0)" }.joined(separator: "+")
        }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let output = folder.appendingPathComponent(name)
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "aevalsrc='\(expression(left))|\(expression(right))':s=48000:d=0.02", "-c:a", "pcm_f32le", output.path])
        #expect(made.status == 0, "could not make \(name): \(String(decoding: made.stderr, as: UTF8.self))")
        return output
    }

    /// The seven speaker files of `hrir/`, every one a unit tap for both ears (the level arithmetic of the filter, not a listening-quality HRIR).
    private func makeUnitSet(in data: URL) async throws {
        let hrir = AudioDataLocator.hrirDirectory(in: data)
        try FileManager.default.createDirectory(at: hrir, withIntermediateDirectories: true)
        for name in ["FL", "FR", "FC", "BL", "BR", "SL", "SR"] {
            let file = try await makeHRIR(in: hrir, name: name + ".wav", left: [0: 1], right: [0: 1])
            #expect(file.lastPathComponent == name + ".wav")
        }
    }

    /// An 8- or 6-channel float WAV that is silent except for `signal` on channel `index`.
    private func makeChannelOnly(in folder: URL, layout: Layout, index: Int, name: String, impulseAt: Int? = nil, rate: Int = 48000, seconds: Double = 4) async throws -> URL {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let output = folder.appendingPathComponent(name)
        let source: String
        var arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi"]
        if let impulseAt {
            let expressions = (0..<layout.channels).map { $0 == index ? "if(eq(n,\(impulseAt)),1,0)" : "0" }.joined(separator: "|")
            source = "aevalsrc='\(expressions)':s=\(rate):d=\(seconds):c=\(layout.rawValue)"
            arguments += ["-i", source]
        } else {
            arguments += ["-i", "anoisesrc=d=\(seconds):c=pink:r=\(rate):a=0.2", "-af", "pan=\(layout.rawValue)|\(Self.channelName(layout, index))=c0"]
        }
        arguments += ["-c:a", "pcm_f32le", output.path]
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: arguments)
        #expect(made.status == 0, "could not make \(name): \(String(decoding: made.stderr, as: UTF8.self))")
        return output
    }

    private static func channelName(_ layout: Layout, _ index: Int) -> String {
        let names = layout == .surround71 ? ["FL", "FR", "FC", "LFE", "BL", "BR", "SL", "SR"] : ["FL", "FR", "FC", "LFE", "BL", "BR"]
        return names[index]
    }

    private func makeStereoPink(in folder: URL, name: String, rate: Int, layout: Layout) async throws -> URL {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let output = folder.appendingPathComponent(name)
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "anoisesrc=d=3:c=pink:r=\(rate):a=0.2", "-af", "aformat=channel_layouts=\(layout.rawValue)", "-c:a", "pcm_s16le", output.path])
        #expect(made.status == 0)
        return output
    }

    private func speakerGraph(_ channels: Int, in data: URL, sampleRate: Int? = nil) throws -> String {
        let files = AudioSurroundResolver.speakerFiles(in: data)
        return try #require(R.headphoneSpeakers(channels: channels, files: files, sampleRate: sampleRate))
    }

    private func render(_ input: URL, folder: URL, graph: String?, label: AudioChainLabel = .sur) async throws -> AudioTestSupport.Render {
        var chain = AudioFilterChain()
        if let graph { chain.set(label, graph: graph) }
        return try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain.render(base: ""))
    }

    // MARK: The speaker fallback

    /// Each speaker file feeds its own speaker: a unit impulse on one input channel comes out at that speaker's tap delays.
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun), arguments: [Layout.surround51, .surround71])
    func eachSpeakerFileIsConvolvedWithItsOwnChannel(layout: Layout) async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        let hrir = AudioDataLocator.hrirDirectory(in: data)
        try FileManager.default.createDirectory(at: hrir, withIntermediateDirectories: true)
        let speakers = layout == .surround71 ? ["FL", "FR", "FC", "BL", "BR", "SL", "SR"] : ["FL", "FR", "FC", "BL", "BR"]
        for (j, name) in speakers.enumerated() {
            _ = try await makeHRIR(in: hrir, name: name + ".wav", left: [10 + 6 * j: 0.5], right: [14 + 6 * j: 0.4])
        }
        let graph = try speakerGraph(layout.channels, in: data)
        let indexOf = ["FL": 0, "FR": 1, "FC": 2, "BL": 4, "BR": 5, "SL": 6, "SR": 7]
        for (j, name) in speakers.enumerated() {
            let input = try await makeChannelOnly(in: folder, layout: layout, index: indexOf[name]!, name: "imp-\(name).wav", impulseAt: 2000, seconds: 0.5)
            let result = try await render(input, folder: folder, graph: graph)
            #expect(result.failure == nil && result.channels == 2, "\(name): \(result.failure ?? "") channels \(result.channels)")
            func peak(_ channel: Int) -> Int? {
                var best: (Int, Float)?
                for frame in 0..<result.frames where abs(result.samples[frame * 2 + channel]) > (best?.1 ?? 0.0005) { best = (frame, abs(result.samples[frame * 2 + channel])) }
                return best?.0
            }
            #expect(peak(0) == 2000 + 10 + 6 * j, "\(name): left ear impulse at \(peak(0) ?? -1), expected \(2000 + 10 + 6 * j)")
            #expect(peak(1) == 2000 + 14 + 6 * j, "\(name): right ear impulse at \(peak(1) ?? -1), expected \(2000 + 14 + 6 * j)")
        }
    }

    /// The level matches the dialogue-first downmix for speech in the centre channel (audio-spec 12.4a, same bound as the multichannel-file form).
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun), arguments: [Layout.surround51, .surround71])
    func theSpeakerFallbackKeepsCentreSpeechWithinAboutOneDecibelOfTheDownmix(layout: Layout) async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        try await makeUnitSet(in: data)
        let input = try await makeChannelOnly(in: folder, layout: layout, index: 2, name: "centre.wav")
        let reference = try await render(input, folder: folder, graph: try #require(R.downmix(channels: layout.channels, .dialogueFirst)), label: .dmx)
        let surround = try await render(input, folder: folder, graph: try speakerGraph(layout.channels, in: data))
        #expect(surround.failure == nil && reference.failure == nil, "\(surround.failure ?? "") \(reference.failure ?? "")")
        let difference = 20 * log10(surround.rms() / reference.rms())
        print("MEASURED speaker fallback vs dialogue-first downmix, centre only, \(layout.rawValue): \(String(format: "%+.2f", difference)) dB")
        #expect(abs(difference) < 1.0, "\(layout.rawValue): \(difference) dB from the downmix")
    }

    /// The LFE is not convolved: it is added to both ears at the LFE gain, below what the same signal gets as centre-channel speech. (The makeup gain
    /// that levels speech applies to the LFE path too, so the LFE gain of -6 dB is relative to the speech level, not to the input.)
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func theLFEArrivesAboutSixDecibelsBelowSpeechLevelAtBothEars() async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        try await makeUnitSet(in: data)
        let lfe = try await makeChannelOnly(in: folder, layout: .surround51, index: 3, name: "lfe.wav")
        let centre = try await makeChannelOnly(in: folder, layout: .surround51, index: 2, name: "centre.wav")
        let graph = try speakerGraph(6, in: data)
        let fromLFE = try await render(lfe, folder: folder, graph: graph), fromCentre = try await render(centre, folder: folder, graph: graph)
        #expect(fromLFE.failure == nil && fromCentre.failure == nil)
        let left = 20 * log10(fromLFE.rms(channel: 0) / fromCentre.rms(channel: 0)), right = 20 * log10(fromLFE.rms(channel: 1) / fromCentre.rms(channel: 1))
        print("MEASURED LFE-only vs centre-only through the speaker fallback (same input level): left \(String(format: "%+.2f", left)) dB, right \(String(format: "%+.2f", right)) dB")
        #expect(abs(left - right) < 0.5, "both ears get the same LFE")
        #expect(abs(left - R.surroundLFEGainDB) < 1.0, "the LFE sits \(left) dB from speech level, expected about \(R.surroundLFEGainDB)")
    }

    /// The output keeps the rate of the content: with a 44.1 kHz source the chain ends at 44.1 kHz with the surround, and without the tail it would
    /// end at 48 kHz (so a toggle would reopen the output).
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func theOutputKeepsTheContentSampleRateAndIsStereo() async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        try await makeUnitSet(in: data)
        let input = try await makeStereoPink(in: folder, name: "film-441.wav", rate: 44100, layout: .surround51)
        let plain = try await render(input, folder: folder, graph: nil)
        let withTail = try await render(input, folder: folder, graph: try speakerGraph(6, in: data, sampleRate: 44100))
        let withoutTail = try await render(input, folder: folder, graph: try speakerGraph(6, in: data))
        #expect(withTail.failure == nil && withoutTail.failure == nil)
        print("MEASURED output rate: no filter \(plain.sampleRate) Hz, surround with tail \(withTail.sampleRate) Hz, without tail \(withoutTail.sampleRate) Hz")
        #expect(withTail.channels == 2 && withTail.sampleRate == 44100, "rate \(withTail.sampleRate), channels \(withTail.channels)")
        #expect(withoutTail.sampleRate == 48000, "without the tail the filter's own rate shows: \(withoutTail.sampleRate)")
        #expect(withTail.rms() > 0.001)
    }

    // MARK: A path reaches the filter unchanged

    /// `ametadata` stands in for `sofalizer`: it takes a string option and publishes it through `af-metadata`, so the path can be read back from the
    /// running filter. (The real `sofalizer` is not in this runtime.) Both quoting forms: the bracket form of a graph without pad labels, which is
    /// what a `sofalizer` instance without brackets in its path gets, and the byte-length `%N%` form.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: AudioSurroundRecipeTests.awkwardPaths, [false, true])
    func aPathArrivesAtTheFilterIntactInBothQuotingForms(path: String, padLabels: Bool) async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "in.wav", layout: .stereo, seconds: 4, source: .sine(220))
        let option = "ametadata=mode=add:key=p:" + AudioFilterGraph.option("value", path)
        var chain = AudioFilterChain()
        chain.set(.sur, graph: padLabels ? "[in]" + option + "[out]" : option)
        let text = chain.render(base: "")
        #expect(text.hasPrefix(padLabels || path.contains("[") ? "@sur:lavfi=%" : "@sur:lavfi=["), "\(text)")
        let core = try await AudioTestSupport.playingCore(input: input, af: text)
        var seen: String?
        _ = await AudioTestSupport.wait(timeout: 15) {
            seen = (try? await core.propertyJSON("af-metadata/sur"))?["p"].text
            return seen != nil
        }
        await core.close()
        #expect(seen == path, "the filter saw \(seen ?? "nothing") instead of \(path) (\(text))")
    }

    // MARK: Recovery on a real coordinator

    private struct Rig {
        let harness: AudioCoordinatorHarness
        let controller: AudioEffectController
        let provider: LaunchSurroundProvider
        var c: PlaybackCoordinator { harness.coordinator }
    }

    private func makeRig(folder: URL, data: URL?, lookup: @escaping (String) -> Bool? = { MPVBackend.lavfiFilterAvailable($0) }) throws -> Rig {
        let harness = try AudioCoordinatorHarness(folder: folder)
        let service = try #require(harness.coordinator.commandRuntime?.mediaService)
        let source = FakeAudioDeviceSource(AudioRig.jack)
        let monitor = AudioDeviceMonitor(source: source, settleTime: 1.5, sleep: ManualSettle().sleeper)
        let provider = LaunchSurroundProvider(lookup: lookup, dataDirectory: { data })
        let controller = AudioEffectController(host: CoordinatorAudioEffectHost(coordinator: harness.coordinator), monitor: monitor,
                                               memory: AudioDeviceMemoryStore(load: { nil }, save: { _ in }), scheduler: LiveAudioEffectScheduler(), surround: provider)
        service.audioEffects = controller
        controller.apply(settings: AudioEffectSettings())
        controller.start()
        return Rig(harness: harness, controller: controller, provider: provider)
    }

    private func openFiveOne(_ rig: Rig, folder: URL) async throws -> MPVBackend {
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "film51.wav", layout: .surround51, seconds: 40, source: .pink)
        try await rig.c.open(.init(source: .url(input), autoplay: true, enginePreference: .mpv))
        let core = try #require(rig.c.mpv)
        #expect(await AudioTestSupport.wait(timeout: 30) { rig.controller.appliedPlan != nil }, "no plan after the open")
        return core
    }

    private func labels(_ core: MPVBackend) async throws -> [String] { try await core.propertyJSON("af").items.compactMap { $0["label"].text } }

    /// The sound is still there: the audio output exists and has stereo, and the position moves.
    private func expectStillPlaying(_ core: MPVBackend, _ message: String) async throws {
        let before = await core.playbackSnapshot().position
        #expect(await AudioTestSupport.wait(timeout: 20) { await core.playbackSnapshot().position > before + 1.0 }, "\(message): the position does not move")
        let params = try? await core.propertyJSON("audio-out-params")
        let channels = params?["channel-count"].double
        #expect(channels == 2, "\(message): the audio output has \(channels.map { String($0) } ?? "no") channels")
    }

    /// Valid headers, a codec no decoder knows: the checks of the files pass, the dry run of the graph does not. The graph is never written, the file
    /// keeps its audio, and the next files do not meet the graph either.
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func aDataFileThatPassesTheChecksButCannotBeOpenedIsDroppedOnceAndTheFileKeepsItsAudio() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        var set = SurroundFixtures.fullHRIR
        set["FC"] = SurroundFixtures.wav(formatTag: 0x1234, data: Array(repeating: 7, count: 4096))
        let data = try SurroundFixtures.makeData(in: folder, hrir: set)
        let rig = try makeRig(folder: folder, data: data)
        defer { rig.harness.close() }
        do {
            let core = try await openFiveOne(rig, folder: folder)
            #expect(rig.provider.resolution.availability == .refused, "the provider gave the instance up: \(rig.provider.resolution.availability)")
            let plan = try #require(rig.controller.appliedPlan)
            #expect(plan.instances[.sur] == nil && plan.instances[.dmx] != nil && plan.statusLine.contains("耳机环绕不可用"), "\(plan.statusLine)")
            let held = try await labels(core)
            #expect(!held.contains("sur") && held.contains("dmx"), "\(held)")
            try await expectStillPlaying(core, "corrupt data file")
            // A second file opens with the chain as it is now: it has audio.
            let again = try await AudioTestSupport.makeMedia(in: folder, name: "film51b.wav", layout: .surround51, seconds: 20, source: .pink)
            try await rig.c.open(.init(source: .url(again), autoplay: true, enginePreference: .mpv))
            let second = try #require(rig.c.mpv)
            try await expectStillPlaying(second, "the next file")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    /// A file that was there at launch and is gone when the plan is made is not named by any graph; nothing is given up for good.
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func aDataFileThatVanishesAfterTheLaunchDecisionIsNotUsed() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        try await makeUnitSet(in: data)
        let rig = try makeRig(folder: folder, data: data)
        defer { rig.harness.close() }
        do {
            // The decision is made at the first question, before the file goes.
            guard case .headphoneSpeakers = rig.provider.provider else { Issue.record("the fallback was not chosen: \(rig.provider.resolution)"); return }
            try FileManager.default.removeItem(at: AudioDataLocator.speakerFile("BR", in: AudioDataLocator.hrirDirectory(in: data)))
            let core = try await openFiveOne(rig, folder: folder)
            let plan = try #require(rig.controller.appliedPlan)
            #expect(plan.instances[.sur] == nil && plan.instances[.dmx] != nil && plan.statusLine.contains("耳机环绕不可用"), "\(plan.statusLine)")
            try await expectStillPlaying(core, "vanished data file")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    // MARK: The dry run itself

    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func theDryRunAcceptsAGoodGraphAndRefusesBrokenOnes() async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        try await makeUnitSet(in: data)
        let good = try speakerGraph(6, in: data, sampleRate: 48000)
        #expect(await AudioSurroundPreflight.run(graph: good, channels: 6, sampleRate: 48000), "a good graph runs")
        #expect(await AudioSurroundPreflight.run(graph: try speakerGraph(6, in: data, sampleRate: 44100), channels: 6, sampleRate: 44100))
        #expect(await !AudioSurroundPreflight.run(graph: "nosuchfilter=x=1", channels: 6, sampleRate: 48000), "a filter that does not exist")
        #expect(await !AudioSurroundPreflight.run(graph: good, channels: 2, sampleRate: 48000), "a layout the surround does not serve")
        let hrir = AudioDataLocator.hrirDirectory(in: data)
        try Data(SurroundFixtures.wav(formatTag: 0x1234)).write(to: AudioDataLocator.speakerFile("FC", in: hrir))
        #expect(await !AudioSurroundPreflight.run(graph: good, channels: 6, sampleRate: 48000), "a file no decoder opens")
        try FileManager.default.removeItem(at: AudioDataLocator.speakerFile("FL", in: hrir))
        #expect(await !AudioSurroundPreflight.run(graph: good, channels: 6, sampleRate: 48000), "a file that is not there")
    }

    /// A file that fails the checks (not what it must be) is never put into a graph: nothing is refused because nothing is written.
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func aDataFileThatFailsTheChecksNeverReachesTheRuntime() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        var set = SurroundFixtures.fullHRIR
        set["FL"] = Array("this is not a wave file".utf8)
        let data = try SurroundFixtures.makeData(in: folder, sofa: Array("not hdf5".utf8), hrir: set)
        let rig = try makeRig(folder: folder, data: data)
        defer { rig.harness.close() }
        do {
            let core = try await openFiveOne(rig, folder: folder)
            #expect(rig.provider.resolution.availability != .refused && rig.provider.provider == .unavailable)
            let plan = try #require(rig.controller.appliedPlan)
            #expect(plan.instances[.sur] == nil && plan.instances[.dmx] != nil && plan.statusLine.contains("耳机环绕不可用"))
            try await expectStillPlaying(core, "unusable data files")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    /// With the folder missing altogether: the same.
    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func withoutADataFolderTheFileGetsTheDialogueFirstDownmix() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let rig = try makeRig(folder: folder, data: nil)
        defer { rig.harness.close() }
        do {
            let core = try await openFiveOne(rig, folder: folder)
            #expect(rig.provider.provider == .unavailable)
            let plan = try #require(rig.controller.appliedPlan)
            #expect(plan.instances[.dmx] != nil && plan.statusLine.contains("耳机环绕不可用"))
            try await expectStillPlaying(core, "no data folder")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    /// The working fallback end to end: the controller writes the speaker graph, mpv lists `@sur`, the output is stereo and the file plays.
    @Test(.enabled(if: SurroundRuntime.fallbackTestsCanRun))
    func theSpeakerFallbackRunsThroughTheControllerOnAFiveOneFile() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("AudioData", isDirectory: true)
        try await makeUnitSet(in: data)
        let rig = try makeRig(folder: folder, data: data)
        defer { rig.harness.close() }
        do {
            let core = try await openFiveOne(rig, folder: folder)
            let plan = try #require(rig.controller.appliedPlan)
            #expect(plan.instances[.sur] != nil && plan.instances[.dmx] == nil && plan.statusLine.contains("耳机环绕"), "\(plan.statusLine)")
            #expect(rig.provider.resolution.availability == .fallback)
            #expect(try await labels(core).contains("sur"))
            try await expectStillPlaying(core, "fallback surround")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    // MARK: sofalizer (runs only where the runtime and the data file exist)

    private func sofaData(in folder: URL, awkwardName: String? = nil) throws -> URL {
        let source = try #require(SurroundRuntime.sofaFolder)
        let target = awkwardName.map { folder.appendingPathComponent($0, isDirectory: true) } ?? folder.appendingPathComponent("AudioData", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: AudioDataLocator.sofaFile(in: source), to: AudioDataLocator.sofaFile(in: target))
        return target
    }

    @Test("SKIPPED unless the runtime has sofalizer and FLAYER_AUDIO_DATA_DIR holds the SOFA file", .enabled(if: SurroundRuntime.sofaTestsCanRun), arguments: [Layout.surround51, .surround71])
    func theSOFAGraphRunsAndKeepsCentreSpeechNearTheDownmix(layout: Layout) async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = try sofaData(in: folder, awkwardName: "数据 a,b'c:d")
        let resolution = AudioSurroundResolver.resolve(filters: try #require(AudioSurroundFilters.read { MPVBackend.lavfiFilterAvailable($0) }), dataDirectory: data)
        guard case .sofalizer(let path) = resolution.provider else { Issue.record("sofalizer was not chosen: \(resolution)"); return }
        #expect(path.contains("数据 a,b'c:d"), "the folder name with awkward characters is part of the path")
        let input = try await makeChannelOnly(in: folder, layout: layout, index: 2, name: "centre.wav")
        let reference = try await render(input, folder: folder, graph: try #require(R.downmix(channels: layout.channels, .dialogueFirst)), label: .dmx)
        let surround = try await render(input, folder: folder, graph: R.sofalizer(channels: layout.channels, sofaPath: path, sampleRate: 48000))
        #expect(surround.failure == nil, "libmpv rejected the sofalizer graph: \(surround.failure ?? "")")
        #expect(surround.channels == 2 && surround.sampleRate == 48000 && surround.rms() > 0.001)
        let difference = 20 * log10(surround.rms() / reference.rms())
        print("MEASURED sofalizer vs dialogue-first downmix, centre only, \(layout.rawValue), gain \(R.sofalizerGainDB(channels: layout.channels)) dB: \(String(format: "%+.2f", difference)) dB")
        #expect(abs(difference) < 1.0, "\(layout.rawValue): \(difference) dB from the downmix; set sofalizerGainDB to about \(-difference + R.sofalizerGainDB(channels: layout.channels))")
    }

    @Test("SKIPPED unless the runtime has sofalizer and FLAYER_AUDIO_DATA_DIR holds the SOFA file", .enabled(if: SurroundRuntime.sofaTestsCanRun))
    func aSOFAGraphKeepsTheContentRateOfA44kHzFile() async throws {
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = try sofaData(in: folder)
        let input = try await makeStereoPink(in: folder, name: "film-441.wav", rate: 44100, layout: .surround51)
        let path = AudioDataLocator.sofaFile(in: data).path
        let result = try await render(input, folder: folder, graph: R.sofalizer(channels: 6, sofaPath: path, sampleRate: 44100))
        #expect(result.failure == nil && result.channels == 2 && result.sampleRate == 44100 && result.rms() > 0.001, "rate \(result.sampleRate), \(result.failure ?? "")")
    }

    /// A file with the HDF5 signature and nothing else: passes the checks, the filter cannot load it. The controller drops the instance and the file keeps its audio.
    @Test("SKIPPED unless the runtime has sofalizer and FLAYER_AUDIO_DATA_DIR holds the SOFA file", .enabled(if: SurroundRuntime.sofaTestsCanRun))
    func aCorruptSOFAFileIsDroppedOnceAndTheFileKeepsItsAudio() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let data = try SurroundFixtures.makeData(in: folder, sofa: SurroundFixtures.goodSOFA)
        let rig = try makeRig(folder: folder, data: data)
        defer { rig.harness.close() }
        do {
            let core = try await openFiveOne(rig, folder: folder)
            #expect(rig.provider.resolution.availability == .refused)
            let plan = try #require(rig.controller.appliedPlan)
            #expect(plan.instances[.sur] == nil && plan.instances[.dmx] != nil && plan.statusLine.contains("耳机环绕不可用"))
            try await expectStillPlaying(core, "corrupt SOFA")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }

    @Test("SKIPPED unless the runtime has sofalizer and FLAYER_AUDIO_DATA_DIR holds the SOFA file", .enabled(if: SurroundRuntime.sofaTestsCanRun))
    func theRealSOFAFileRunsThroughTheControllerOnAFiveOneFile() async throws {
        _ = NSApplication.shared
        let folder = try AudioTestSupport.makeFolder("surround"); defer { try? FileManager.default.removeItem(at: folder) }
        let rig = try makeRig(folder: folder, data: SurroundRuntime.sofaFolder)
        defer { rig.harness.close() }
        do {
            let core = try await openFiveOne(rig, folder: folder)
            let plan = try #require(rig.controller.appliedPlan)
            #expect(rig.provider.resolution.availability == .available && plan.instances[.sur] != nil && plan.instances[.dmx] == nil)
            #expect(try await labels(core).contains("sur"))
            try await expectStillPlaying(core, "sofalizer")
            await rig.c.shutdown(); rig.controller.stop()
        } catch { await rig.c.shutdown(); rig.controller.stop(); throw error }
    }
}
