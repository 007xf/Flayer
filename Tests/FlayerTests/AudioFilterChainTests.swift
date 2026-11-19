import Foundation
import Testing
@testable import Flayer

/// Pure rendering of the `af` value: order, quoting, escaping, bypass and removal rules. No libmpv.
@Suite("Audio filter chain rendering")
struct AudioFilterChainTests {
    private let base = "lavfi=[aformat=channel_layouts=stereo,equalizer=f=1000:t=q:w=1:g=6]"
    private let pin = "lavfi=[aformat=sample_fmts=fltp]"

    @Test func anEmptyChainLeavesTheBaseGraphUntouched() {
        let chain = AudioFilterChain()
        #expect(chain.render(base: "") == "")
        #expect(chain.render(base: base) == base)
        let quoted = "lavfi=%27%asplit[a][b];[a][b]amix=2"
        #expect(chain.render(base: quoted) == quoted)
    }

    @Test func instancesFollowTheBaseInTheFixedOrderWhateverTheInsertionOrder() {
        var chain = AudioFilterChain()
        for label in AudioChainLabel.allCases.reversed() { chain.set(label, graph: "volume=\(label.rawValue.count)dB") }
        #expect(chain.ordered.map(\.label.rawValue) == ["dmx", "sur", "mi", "norm", "eq", "dev", "voice", "night", "lim"])
        let rendered = chain.render(base: base)
        #expect(rendered.hasPrefix(base + ",@dmx:lavfi=[volume=3dB],@sur:lavfi=[volume=3dB]," + pin + ",@mi:"))
        #expect(rendered.hasSuffix(",@night:lavfi=[volume=5dB],@lim:lavfi=[volume=3dB]"))
        let labels = rendered.split(separator: ",").compactMap { $0.hasPrefix("@") ? String($0.dropFirst().prefix { $0 != ":" }) : nil }
        #expect(labels == ["dmx", "sur", "mi", "norm", "eq", "dev", "voice", "night", "lim"])
        // Without a base the first entry is the first instance.
        #expect(chain.render(base: "").hasPrefix("@dmx:"))
    }

    @Test func theRecipesOfTheSpecRenderExactly() {
        var chain = AudioFilterChain()
        chain.set(.mi, graph: "ebur128=metadata=1")
        chain.set(.norm, graph: "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1")
        chain.set(.eq, graph: "volume=-5.5dB,equalizer=f=62.5:t=o:w=1:g=4")
        chain.set(.lim, graph: "alimiter=limit=0.891:level=0:attack=5:release=50:latency=1")
        #expect(chain.render(base: "") ==
            pin + ",@mi:lavfi=[ebur128=metadata=1],@norm:lavfi=[dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1],"
            + "@eq:lavfi=[volume=-5.5dB,equalizer=f=62.5:t=o:w=1:g=4],@lim:lavfi=[alimiter=limit=0.891:level=0:attack=5:release=50:latency=1]")
        chain.set(.dmx, graph: "pan=stereo|FL=0.55*c0+0.55*c2+0.28*c4|FR=0.55*c1+0.55*c2+0.28*c5")
        #expect(chain.render(base: "").hasPrefix("@dmx:lavfi=[pan=stereo|FL=0.55*c0+0.55*c2+0.28*c4|FR=0.55*c1+0.55*c2+0.28*c5]," + pin + ",@mi:"))
    }

    @Test func graphsWithPadLabelsUseByteLengthQuoting() {
        let graph = "asplit[a][b];[a][b]amix=inputs=2:normalize=0"
        var chain = AudioFilterChain()
        chain.set(.sur, graph: graph)
        #expect(chain.render(base: "") == "@sur:lavfi=%\(graph.utf8.count)%" + graph)
        // Escaped brackets in a path are brackets too.
        let path = "amovie=/tmp/a\\[1\\].wav"
        chain.set(.sur, graph: path)
        #expect(chain.render(base: "") == "@sur:lavfi=%\(path.utf8.count)%" + path)
        // Non-ASCII: the count is bytes.
        let unicode = "amovie=/tmp/声音.wav[x];[x]anull"
        chain.set(.sur, graph: unicode)
        #expect(unicode.utf8.count > unicode.count)
        #expect(chain.render(base: "") == "@sur:lavfi=%\(unicode.utf8.count)%" + unicode)
    }

    @Test func renderedValuesAreReadBackByTheReaderTheVerificationUses() throws {
        var chain = AudioFilterChain()
        chain.set(.mi, graph: "ebur128=metadata=1")
        chain.set(.sur, graph: "amovie=/tmp/声音 a,b'c.wav[x];[x]anull")
        chain.set(.eq, graph: "volume=-3dB,equalizer=f=1000:t=o:w=1:g=2")
        chain.setBypassed(.eq, true)
        let entries = try #require(MPVFilterList.parse(chain.render(base: base)))
        #expect(entries.map(\.label) == [nil, "sur", nil, "mi", "eq"])
        #expect(entries.map(\.enabled) == [true, true, true, true, false])
        #expect(entries[1].value == "amovie=/tmp/声音 a,b'c.wav[x];[x]anull")
        #expect(entries[2].value == "aformat=sample_fmts=fltp")
        #expect(entries[4].value == "volume=-3dB,equalizer=f=1000:t=o:w=1:g=2")
    }

    @Test func aBypassedInstanceStaysInTheListMarkedDisabled() {
        var chain = AudioFilterChain()
        chain.set(.eq, graph: "volume=-3dB")
        chain.setBypassed(.eq, true)
        #expect(chain.render(base: "") == "@eq:!lavfi=[volume=-3dB]")
        #expect(!chain.isActive && !chain.isEmpty)
        chain.setBypassed(.eq, false)
        #expect(chain.render(base: "") == "@eq:lavfi=[volume=-3dB]")
        #expect(chain.isActive)
        chain.setBypassed(.lim, true)   // absent: nothing happens
        #expect(chain[.lim] == nil)
    }

    @Test func replacingAnInstanceKeepsItsPlaceAndEnablesIt() {
        var chain = AudioFilterChain()
        chain.set(.mi, graph: "ebur128=metadata=1")
        chain.set(.eq, graph: "volume=-3dB")
        chain.setBypassed(.eq, true)
        chain.set(.eq, graph: "volume=-6dB")
        #expect(chain.render(base: "") == pin + ",@mi:lavfi=[ebur128=metadata=1],@eq:lavfi=[volume=-6dB]")
        chain.set(.eq, graph: "")
        #expect(chain.render(base: "") == pin + ",@mi:lavfi=[ebur128=metadata=1]")
    }

    @Test func statefulInstancesAreBypassedNotRemovedInLivePlayback() {
        var chain = AudioFilterChain()
        for label in [AudioChainLabel.mi, .norm, .eq, .lim] { chain.set(label, graph: "anull") }
        #expect(AudioChainLabel.allCases.filter(\.isStateful) == [.mi, .norm])
        #expect(chain.remove(.mi, live: true) == .bypassed)
        #expect(chain.remove(.norm, live: true) == .bypassed)
        #expect(chain.remove(.eq, live: true) == .removed)
        #expect(chain.remove(.lim, live: true) == .removed)
        #expect(chain.remove(.lim, live: true) == .notPresent)
        #expect(chain.render(base: "") == pin + ",@mi:!lavfi=[anull],@norm:!lavfi=[anull]")
        // Outside live playback a stateful instance is removed.
        #expect(chain.remove(.mi, live: false) == .removed)
        #expect(chain[.norm]?.bypassed == true)
    }

    // MARK: The format pin

    @Test func theFormatPinStandsOnceBeforeTheFirstStatefulInstanceAndOnlyThen() {
        #expect(AudioEffectRecipes.formatPin == "aformat=sample_fmts=fltp" && AudioFilterChain.formatPinEntry == pin)
        // No stateful instance, no pin: what is sent is what was sent before the pin existed.
        var chain = AudioFilterChain()
        for label in [AudioChainLabel.dmx, .sur, .eq, .dev, .voice, .night, .lim] { chain.set(label, graph: "volume=1dB") }
        #expect(!chain.render(base: base).contains("sample_fmts"))
        // The meter alone, the normaliser alone, both: one pin, directly before the first of them, after `@dmx` and `@sur`.
        chain.set(.norm, graph: "anull")
        #expect(chain.render(base: "").components(separatedBy: pin).count == 2)
        #expect(chain.render(base: "").contains("@sur:lavfi=[volume=1dB]," + pin + ",@norm:lavfi=[anull],@eq:"))
        chain.set(.mi, graph: "anull")
        #expect(chain.render(base: base).components(separatedBy: pin).count == 2)
        #expect(chain.render(base: base).contains("@sur:lavfi=[volume=1dB]," + pin + ",@mi:lavfi=[anull],@norm:lavfi=[anull],@eq:"))
        // Without a base the pin is not the first entry when `@dmx` is there, and is when nothing stands in front.
        var meter = AudioFilterChain(); meter.set(.mi, graph: "anull")
        #expect(meter.render(base: "") == pin + ",@mi:lavfi=[anull]")
        #expect(meter.render(base: base) == base + "," + pin + ",@mi:lavfi=[anull]")
    }

    @Test func aBypassedStatefulInstanceKeepsThePinSoTheOtherOnesAreNotRewritten() {
        var chain = AudioFilterChain()
        chain.set(.mi, graph: "anull"); chain.set(.norm, graph: "anull")
        let both = chain.render(base: "")
        chain.setBypassed(.mi, true)
        #expect(chain.render(base: "") == pin + ",@mi:!lavfi=[anull],@norm:lavfi=[anull]")
        chain.setBypassed(.mi, false)
        #expect(chain.render(base: "") == both)
        // Removing the first stateful instance moves the pin to the next one.
        _ = chain.remove(.mi, live: false)
        #expect(chain.render(base: "") == pin + ",@norm:lavfi=[anull]")
        _ = chain.remove(.norm, live: false)
        #expect(chain.render(base: "") == "")
    }

    /// Everything that finds an entry of mpv's list does so by label. The pin has none, like the base graph, so it can neither be
    /// taken for an instance nor shift one.
    @Test func thePinIsNeverAnInstanceLabel() throws {
        var chain = AudioFilterChain()
        chain.set(.mi, graph: "ebur128=metadata=1"); chain.set(.eq, graph: "volume=-3dB")
        let entries = try #require(MPVFilterList.parse(chain.render(base: base)))
        #expect(entries.count == 4 && entries[2].label == "mi" && entries[1].label == nil && entries[1].value == AudioEffectRecipes.formatPin)
        #expect(entries.compactMap(\.label) == chain.ordered.map(\.label.rawValue))
    }

    @Test func aFailedWriteCanPutALabelBack() {
        var chain = AudioFilterChain()
        chain.set(.eq, graph: "volume=-3dB")
        let before = chain[.eq]
        chain.set(.eq, graph: "volume=-6dB")
        chain.restore(.eq, to: before)
        #expect(chain.render(base: "") == "@eq:lavfi=[volume=-3dB]")
        chain.restore(.eq, to: nil)
        #expect(chain.isEmpty)
    }

    @Test func existingProducersKeepTheirStrings() {
        // The base graph and the labelled slots of the existing producers are composed exactly as before.
        #expect(PlaybackCoordinator.composeFilters(base, extra: ["60-audio-fx": "volume=0.5"])
            == "lavfi=[aformat=channel_layouts=stereo,equalizer=f=1000:t=q:w=1:g=6,volume=0.5]")
        var chain = AudioFilterChain()
        chain.set(.lim, graph: "alimiter=limit=0.891")
        let composed = chain.render(base: PlaybackCoordinator.composeFilters(base, extra: ["60-audio-fx": "volume=0.5"]))
        #expect(composed == "lavfi=[aformat=channel_layouts=stereo,equalizer=f=1000:t=q:w=1:g=6,volume=0.5],@lim:lavfi=[alimiter=limit=0.891]")
    }

    // MARK: Escaping of file names inside a graph

    @Test(arguments: [
        (#"/tmp/plain.sofa"#, #"/tmp/plain.sofa"#),
        (#"/tmp/with space/声音.sofa"#, #"/tmp/with space/声音.sofa"#),
        (#"/tmp/a,b.sofa"#, #"/tmp/a\,b.sofa"#),
        (#"/tmp/a:b.sofa"#, #"/tmp/a\\:b.sofa"#),
        (#"/tmp/it's.sofa"#, #"/tmp/it\\\'s.sofa"#),
        (#"/tmp/a[1].sofa"#, #"/tmp/a\[1\].sofa"#),
        (#"/tmp/a=b;c.sofa"#, #"/tmp/a\=b\;c.sofa"#),
        (#"/tmp/a\b.sofa"#, #"/tmp/a\\\\b.sofa"#),
    ])
    func optionValuesPassBothEscapingLevels(path: String, escaped: String) {
        #expect(AudioFilterGraph.optionValue(path) == escaped)
    }

    @Test func aKeyedOptionKeepsAnEqualsSignInsideTheValue() {
        #expect(AudioFilterGraph.option("filename", "/tmp/a=b.wav") == #"filename=/tmp/a\=b.wav"#)
    }
}
