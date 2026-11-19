import Foundation
import Testing
@testable import Flayer

/// The recipes and the plans of the policy on the real libmpv (silent: `ao=pcm` into a scratch file) and the
/// ffmpeg helper: the graph parses and runs on synthetic 2.0, 5.1 and 7.1 input, nothing shifts the content, the
/// night strengths are ordered, and the `headphone` fallback is levelled against the dialogue-first downmix.
@Suite("Audio effect recipes in libmpv", .serialized)
struct AudioEffectRecipeNativeTests {
    private typealias R = AudioEffectRecipes
    typealias Layout = AudioTestSupport.Layout

    /// One recipe on one input layout, and the channel count it must come out with.
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let label: AudioChainLabel
        let graph: String
        let layout: Layout
        let outputChannels: Int
        var testDescription: String { "\(name) on \(layout.rawValue)" }
    }

    /// Every recipe the policy can write, on stereo and 5.1 (the channel-agnostic ones keep the layout); the
    /// downmixes on the layouts they are written for.
    static let cases: [Case] = {
        var graphs: [(String, AudioChainLabel, String)] = [("meter", .mi, R.meter),
            ("limiter wired", .lim, R.limiter(ceiling: R.limiterCeiling)), ("limiter bluetooth", .lim, R.limiter(ceiling: R.limiterCeilingBluetooth))]
        for preset in AudioTasteEQ.allCases { for bt in [false, true] { if let g = R.taste(preset, bluetooth: bt) { graphs.append(("taste \(preset.rawValue) bt=\(bt)", .eq, g)) } } }
        for curve in [AudioDeviceCurve.builtInSpeakers, .headphones, .bluetoothHeadphones] { graphs.append(("curve \(curve.rawValue)", .dev, R.deviceCurve(curve))) }
        for s in AudioEffectStrength.allCases { graphs.append(("night \(s.rawValue)", .night, R.night(s))); graphs.append(("voice \(s.rawValue)", .voice, R.voice(s))) }
        for (name, strategy, bt) in [("light", AudioLoudnessStrategy.light, false), ("strong", .strong, false), ("precise", .precise, false), ("precise bt", .precise, true)] {
            graphs.append(("loudness \(name)", .norm, R.loudness(strategy, bluetooth: bt, sampleRate: 48000) ?? ""))
        }
        var result: [Case] = []
        for layout in [Layout.stereo, .surround51] {
            for (name, label, graph) in graphs { result.append(Case(name: name, label: label, graph: graph, layout: layout, outputChannels: layout.channels)) }
        }
        for layout in [Layout.surround51, .surround71] {
            for kind in [AudioDownmixKind.dialogueFirst, .voice] {
                result.append(Case(name: "downmix \(kind.rawValue)", label: .dmx, graph: R.downmix(channels: layout.channels, kind) ?? "", layout: layout, outputChannels: 2))
            }
        }
        return result
    }()

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: AudioEffectRecipeNativeTests.cases)
    func everyRecipeParsesAndRunsOnSyntheticInput(recipe: Case) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!recipe.graph.isEmpty)
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "in.wav", layout: recipe.layout, seconds: 4, source: .pink)
        var chain = AudioFilterChain()
        chain.set(recipe.label, graph: recipe.graph)
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain.render(base: ""))
        #expect(render.failure == nil, "libmpv rejected \(chain.render(base: "")): \(render.failure ?? "")")
        #expect(render.channels == recipe.outputChannels, "\(recipe.testDescription) came out with \(render.channels) channels")
        #expect(render.rms() > 0.001, "\(recipe.testDescription) produced silence")
        let items = render.af.items
        #expect(items.compactMap { $0["label"].text } == [recipe.label.rawValue], "mpv built the labelled instance")
    }

    // MARK: Nothing shifts the content

    static let shiftFree: [Case] = cases.filter { $0.layout == .stereo && $0.label != .norm && $0.label != .mi }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: AudioEffectRecipeNativeTests.shiftFree)
    func noRecipeMovesTheStartOfTheContent(recipe: Case) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "tone.wav", layout: .stereo, seconds: 5, source: .toneAfter(seconds: 3))
        let plain = try await AudioTestSupport.renderPCM(input: input, folder: folder)
        var chain = AudioFilterChain()
        chain.set(recipe.label, graph: recipe.graph)
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain.render(base: ""))
        #expect(render.failure == nil, "\(render.failure ?? "")")
        let base = try #require(plain.onset(threshold: 0.01)), moved = try #require(render.onset(threshold: 0.01))
        #expect(abs(moved - base) < 0.002, "\(recipe.name) moved the onset from \(base) s to \(moved) s")
    }

    // MARK: Night strengths are ordered

    /// Loudness range (LU) of a stepped signal after `graph`, read from the ebur128 summary of the ffmpeg helper.
    private func loudnessRange(afterFilter graph: String?, in folder: URL) async throws -> Double {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let expression = "aevalsrc='sin(2*PI*220*t)*(0.4*lt(mod(t,18),6)+0.08*gte(mod(t,18),6)*lt(mod(t,18),12)+0.2*gte(mod(t,18),12))':s=48000:d=36"
        let chain = (graph.map { $0 + "," } ?? "") + "ebur128"
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-nostats", "-f", "lavfi", "-i", expression, "-af", chain, "-f", "null", "-"])
        #expect(result.status == 0, "ffmpeg failed on \(chain)")
        let text = String(decoding: result.stderr, as: UTF8.self)
        let regex = try NSRegularExpression(pattern: #"\bLRA:\s+(-?[0-9.]+)\s+LU"#)
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let last = try #require(matches.last, "no LRA in the ebur128 output")
        let range = try #require(Range(last.range(at: 1), in: text))
        return try #require(Double(text[range]))
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func nightStrengthsNarrowTheLoudnessRangeInOrder() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await loudnessRange(afterFilter: nil, in: folder)
        let light = try await loudnessRange(afterFilter: R.night(.light), in: folder)
        let medium = try await loudnessRange(afterFilter: R.night(.medium), in: folder)
        let strong = try await loudnessRange(afterFilter: R.night(.strong), in: folder)
        print("MEASURED night LRA (LU) input \(input) light \(light) medium \(medium) strong \(strong)")
        #expect(input > light + 0.5, "light narrows the range: \(input) -> \(light) LU")
        #expect(light > medium + 0.3, "medium is stronger than light: \(light) -> \(medium) LU")
        #expect(medium > strong + 0.3, "strong is stronger than medium: \(medium) -> \(strong) LU")
    }

    // MARK: The headphone fallback is levelled against the dialogue-first downmix

    /// A 12- or 16-channel float WAV of unit impulses: every speaker feeds both ears with a unit tap. Not a
    /// listening-quality HRIR; it shows the level arithmetic of the `headphone` filter.
    private func makeUnitHRIR(in folder: URL, channels: Int) async throws -> URL {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let output = folder.appendingPathComponent("hrir-\(channels).wav")
        let expression = Array(repeating: "if(eq(n,0),1,0)", count: channels * 2).joined(separator: "|")
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "aevalsrc='\(expression)':s=48000:d=0.02", "-c:a", "pcm_f32le", output.path])
        #expect(made.status == 0, "could not make the HRIR: \(String(decoding: made.stderr, as: UTF8.self))")
        return output
    }

    /// Pink noise on the centre channel only.
    private func makeCentreOnly(in folder: URL, layout: Layout) async throws -> URL {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let output = folder.appendingPathComponent("centre-\(layout.channels).wav")
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "anoisesrc=d=4:c=pink:r=48000:a=0.2", "-af", "pan=\(layout.rawValue)|FC=c0", "-c:a", "pcm_s16le", output.path])
        #expect(made.status == 0)
        return output
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable && (MPVBackend.lavfiFilterAvailable("headphone") ?? true)), arguments: [Layout.surround51, .surround71])
    func theFallbackKeepsCentreSpeechWithinAboutOneDecibelOfTheDownmix(layout: Layout) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let hrir = try await makeUnitHRIR(in: folder, channels: layout.channels)
        let input = try await makeCentreOnly(in: folder, layout: layout)
        let graph = try #require(R.headphoneFallback(channels: layout.channels, hrirPath: hrir.path))
        var downmix = AudioFilterChain(), surround = AudioFilterChain()
        downmix.set(.dmx, graph: try #require(R.downmix(channels: layout.channels, .dialogueFirst)))
        surround.set(.sur, graph: graph)
        let reference = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: downmix.render(base: ""))
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: surround.render(base: ""))
        #expect(render.failure == nil, "libmpv rejected the fallback graph: \(render.failure ?? "")")
        #expect(render.channels == 2 && reference.channels == 2)
        let difference = 20 * log10(render.rms() / reference.rms())
        print("MEASURED headphone fallback vs dialogue-first downmix, centre only, \(layout.rawValue): \(String(format: "%+.2f", difference)) dB")
        #expect(abs(difference) < 1.0, "\(layout.rawValue): the fallback is \(difference) dB from the downmix")
    }

    // MARK: Plans on the real libmpv

    /// What the policy writes for representative situations loads and plays; the output has the channel count the
    /// plan promises. Surround uses the `headphone` fallback with the synthetic HRIR (the runtime may have no `sofalizer`).
    @Test(.enabled(if: AudioTestSupport.nativeAvailable && (MPVBackend.lavfiFilterAvailable("headphone") ?? true)))
    func theChainOfEachPlanLoadsAndKeepsItsPromise() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let hrir51 = try await makeUnitHRIR(in: folder, channels: 6), hrir71 = try await makeUnitHRIR(in: folder, channels: 8)
        let provider = AudioSurroundProvider.headphoneFallback(hrirByChannels: [6: hrir51.path, 8: hrir71.path])
        let speakers = AudioDeviceFacts(deviceClass: .builtInSpeakers, transport: .builtIn, name: "Mac 内置扬声器", uid: "spk")
        let airpods = AudioDeviceFacts(deviceClass: .airPods, transport: .bluetooth, name: "AirPods Pro", uid: "ap")
        let hdmi = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .hdmi, name: "Receiver", uid: "hd")
        func plan(_ layout: Layout, _ device: AudioDeviceFacts, _ mode: AudioEffectMode = .smart, kind: AudioContentKind = .film, live: Bool = false,
                  loudness: AudioLoudnessChoice = .automatic) -> AudioEffectPlan {
            var settings = AudioEffectSettings()
            settings.mode = mode; settings.loudness = loudness; settings.custom.night = .medium; settings.custom.voice = .light; settings.custom.taste = .warm
            var inputs = AudioEffectInputs(content: AudioContentFacts(channelCount: layout.channels, kind: kind, isLive: live), settings: settings, device: device)
            inputs.surroundProvider = provider
            return AudioEffectPolicy.plan(inputs)
        }
        let situations: [(String, Layout, AudioEffectPlan, Int)] = [
            ("speakers 5.1 film", .surround51, plan(.surround51, speakers), 2),
            ("speakers stereo live", .stereo, plan(.stereo, speakers, live: true), 2),
            ("airpods 5.1 film surround", .surround51, plan(.surround51, airpods), 2),
            ("airpods 7.1 night", .surround71, plan(.surround71, airpods, .night), 2),
            ("airpods 5.1 voice", .surround51, plan(.surround51, airpods, .voice), 2),
            ("airpods 5.1 custom everything", .surround51, plan(.surround51, airpods, .custom, loudness: .strong), 2),
            ("hdmi 5.1", .surround51, plan(.surround51, hdmi, loudness: .light), 6),
            ("speakers stereo precise", .stereo, plan(.stereo, speakers, loudness: .precise), 2),
        ]
        for (name, layout, plan, channels) in situations {
            let input = try await AudioTestSupport.makeMedia(in: folder, name: "in-\(layout.rawValue).wav", layout: layout, seconds: 4, source: .pink)
            let af = plan.chain.render(base: "")
            let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: af)
            #expect(render.failure == nil, "\(name): libmpv rejected \(af): \(render.failure ?? "")")
            #expect(render.channels == channels, "\(name): \(render.channels) channels, expected \(channels)")
            #expect(render.rms() > 0.001, "\(name): silence")
            let labels = render.af.items.compactMap { $0["label"].text }
            #expect(labels == plan.chain.ordered.map(\.label.rawValue), "\(name): mpv lists \(labels)")
        }
    }
}
