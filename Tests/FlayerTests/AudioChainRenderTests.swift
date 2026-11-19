import Foundation
import Testing
@testable import Flayer

/// The rendered chain on the real libmpv (silent: `ao=pcm` into a scratch file), on 2.0 and 5.1 synthetic files.
@Suite("Audio filter chain in libmpv", .serialized)
struct AudioChainRenderTests {
    private static let recipes: [AudioChainLabel: String] = [
        .mi: "ebur128=metadata=1",
        .norm: "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1",
        .eq: "volume=-5.5dB,equalizer=f=62.5:t=o:w=1:g=4,equalizer=f=125:t=o:w=1:g=3",
        .dev: "volume=-2.5dB,highpass=f=100:poles=2,equalizer=f=200:t=o:w=1:g=2.5,equalizer=f=3500:t=o:w=1:g=1.5",
        .voice: "volume=-3.5dB,equalizer=f=150:t=o:w=1.5:g=-2,equalizer=f=2800:t=o:w=1:g=3,acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2",
        .night: "acompressor=threshold=0.063:ratio=2.5:attack=20:release=300:knee=3:makeup=1.8",
        .lim: "alimiter=limit=0.891:level=0:attack=5:release=50:latency=1",
    ]
    private static let downmix51 = "pan=stereo|FL=0.55*c0+0.55*c2+0.28*c4|FR=0.55*c1+0.55*c2+0.28*c5"
    private static let downmix71 = "pan=stereo|FL=0.52*c0+0.52*c2+0.18*c4+0.18*c6|FR=0.52*c1+0.52*c2+0.18*c5+0.18*c7"

    private func chain(_ labels: [AudioChainLabel], extra: [AudioChainLabel: String] = [:]) -> AudioFilterChain {
        var chain = AudioFilterChain()
        for label in labels { chain.set(label, graph: Self.recipes[label] ?? "anull") }
        for (label, graph) in extra { chain.set(label, graph: graph) }
        return chain
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func theWholeChainLoadsOnStereoAndKeepsStereo() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stereo.wav", layout: .stereo, seconds: 3, source: .pink)
        let plain = try await AudioTestSupport.renderPCM(input: input, folder: folder)
        let af = chain([.mi, .norm, .eq, .dev, .voice, .night, .lim]).render(base: "lavfi=[aformat=channel_layouts=stereo]")
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: af)
        #expect(render.failure == nil, "\(render.failure ?? "")")
        #expect(render.channels == 2 && render.sampleRate == plain.sampleRate)
        #expect(render.rms() > 0.001)
        // mpv reports the entries it built, in the order written, each under its label.
        let items = try #require(render.af.items.isEmpty ? nil : render.af.items)
        #expect(items.compactMap { $0["label"].text } == ["mi", "norm", "eq", "dev", "voice", "night", "lim"])
        #expect(items.allSatisfy { $0["enabled"].bool == true })
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: [AudioTestSupport.Layout.surround51, .surround71])
    func multichannelSafeInstancesKeepFiveOneAndSevenOne(layout: AudioTestSupport.Layout) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "multi.wav", layout: layout, seconds: 2, source: .pink)
        let af = chain([.mi, .norm, .eq, .lim]).render(base: "")
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: af)
        #expect(render.failure == nil, "\(render.failure ?? "")")
        #expect(render.channels == layout.channels, "the chain changed \(layout.rawValue) into \(render.channels) channels")
        #expect(render.rms() > 0.001)
        let items = render.af.items
        #expect(items.compactMap { $0["label"].text } == ["mi", "norm", "eq", "lim"])
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: [AudioTestSupport.Layout.surround51, .surround71])
    func theDownmixInstanceMakesStereoWithTheDialogueChannelAudible(layout: AudioTestSupport.Layout) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "multi.wav", layout: layout, seconds: 3, source: .pink)
        let downmix = layout == .surround51 ? Self.downmix51 : Self.downmix71
        let af = chain([.mi, .norm, .eq, .voice, .night, .lim], extra: [.dmx: downmix]).render(base: "")
        let render = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: af)
        #expect(render.failure == nil, "\(render.failure ?? "")")
        #expect(render.channels == 2, "dialogue-first downmix of \(layout.rawValue) must output stereo, got \(render.channels)")
        #expect(render.rms() > 0.001)
        #expect(render.af.items.first?["label"].text == "dmx", "the downmix runs first")
    }

    @Test(.enabled(if: AudioTestSupport.nativeAvailable))
    func aBypassedInstanceDoesNotProcessAndStaysInTheList() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "stereo.wav", layout: .stereo, seconds: 3, source: .sine(1000))
        var chain = AudioFilterChain()
        chain.set(.eq, graph: "volume=-20dB")
        let plain = try await AudioTestSupport.renderPCM(input: input, folder: folder)
        let active = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain.render(base: ""))
        chain.setBypassed(.eq, true)
        let bypassed = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain.render(base: ""))
        #expect(active.failure == nil && bypassed.failure == nil)
        #expect(active.rms() < plain.rms() * 0.2, "the active instance attenuates by 20 dB")
        #expect(abs(bypassed.rms() - plain.rms()) < plain.rms() * 0.01, "bypassed equals no instance")
        let item = try #require(bypassed.af.items.first)
        #expect(item["label"].text == "eq" && item["enabled"].bool == false)
    }

    // MARK: Paths with spaces, commas, quotes and non-ASCII reach the filter intact

    @Test(.enabled(if: AudioTestSupport.nativeAvailable), arguments: [
        "plain.wav", "with space.wav", "a,b.wav", "it's.wav", "声音 文件.wav", "a:b.wav", "a[1].wav", "a=b;c.wav", "back\\slash.wav", "q\"uote.wav",
    ])
    func filePathsInAGraphSurviveBothEscapingLevels(name: String) async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let input = try await AudioTestSupport.makeMedia(in: folder, name: "main.wav", layout: .stereo, seconds: 2, source: .sine(220))
        // The side file is a loud 1 kHz tone: the main file alone is quiet, so the tone is the proof the path was read.
        let side = folder.appendingPathComponent("side-source.wav")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "sine=frequency=1000:sample_rate=48000:duration=2", "-af", "aformat=channel_layouts=stereo,volume=0.8", "-c:a", "pcm_s16le", side.path])
        #expect(made.status == 0)
        let target = folder.appendingPathComponent(name)
        try FileManager.default.copyItem(at: side, to: target)
        var chain = AudioFilterChain()
        chain.set(.sur, graph: "amovie=\(AudioFilterGraph.option("filename", target.path))[side];[side]anull[s];anull[m];[m][s]amix=inputs=2:duration=first:normalize=0")
        let quiet = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: "lavfi=[volume=0.05]")
        let mixed = try await AudioTestSupport.renderPCM(input: input, folder: folder, af: chain.render(base: "lavfi=[volume=0.05]"))
        #expect(mixed.failure == nil, "libmpv could not build the chain for \(name): \(mixed.failure ?? "")")
        #expect(mixed.rms() > quiet.rms() * 3, "the side file \(name) did not reach the mix")
    }
}
