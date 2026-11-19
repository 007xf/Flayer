import Foundation
import Testing
@testable import Flayer

/// The recipes as text: pinned byte for byte to the parameter table of lab/impl/audio-08 section 9, plus the
/// headroom arithmetic and the rules every recipe keeps. The recipes on the real libmpv are in
/// `AudioEffectRecipeNativeTests`.
@Suite("Audio effect recipes")
struct AudioEffectRecipeTests {
    private typealias R = AudioEffectRecipes

    // MARK: Pinned to audio-08 section 9

    @Test func tasteEqualisersMatchTheTableAndItsBluetoothVariants() {
        #expect(R.taste(.bassBoost, bluetooth: false) == "volume=-5.5dB,equalizer=f=31.25:t=o:w=1:g=4,equalizer=f=62.5:t=o:w=1:g=4,equalizer=f=125:t=o:w=1:g=3,equalizer=f=250:t=o:w=1:g=1.5")
        #expect(R.taste(.bassBoost, bluetooth: true) == "volume=-3.5dB,equalizer=f=31.25:t=o:w=1:g=2.5,equalizer=f=62.5:t=o:w=1:g=2.5,equalizer=f=125:t=o:w=1:g=2,equalizer=f=250:t=o:w=1:g=1")
        #expect(R.taste(.bright, bluetooth: false) == "volume=-5dB,equalizer=f=2000:t=o:w=1:g=1,equalizer=f=4000:t=o:w=1:g=2.5,equalizer=f=8000:t=o:w=1:g=3.5,equalizer=f=16000:t=o:w=1:g=3")
        #expect(R.taste(.bright, bluetooth: true) == "volume=-2.5dB,equalizer=f=2000:t=o:w=1:g=0.5,equalizer=f=4000:t=o:w=1:g=1.5,equalizer=f=8000:t=o:w=1:g=2")
        #expect(R.taste(.cinema, bluetooth: false) == "volume=-6dB,equalizer=f=31.25:t=o:w=1:g=5,equalizer=f=62.5:t=o:w=1:g=4,equalizer=f=125:t=o:w=1:g=2.5,equalizer=f=250:t=o:w=1:g=1,equalizer=f=4000:t=o:w=1:g=1,equalizer=f=8000:t=o:w=1:g=2,equalizer=f=16000:t=o:w=1:g=2")
        #expect(R.taste(.cinema, bluetooth: true) == "volume=-5dB,equalizer=f=31.25:t=o:w=1:g=4,equalizer=f=62.5:t=o:w=1:g=3,equalizer=f=125:t=o:w=1:g=2,equalizer=f=250:t=o:w=1:g=0.5,equalizer=f=4000:t=o:w=1:g=0.5,equalizer=f=8000:t=o:w=1:g=1.5")
        #expect(R.taste(.off, bluetooth: false) == nil)
    }

    @Test func warmIsTheDerivedPreset() {
        #expect(R.taste(.warm, bluetooth: false) == "volume=-3.5dB,equalizer=f=62.5:t=o:w=1:g=2,equalizer=f=125:t=o:w=1:g=2.5,equalizer=f=250:t=o:w=1:g=1.5,equalizer=f=4000:t=o:w=1:g=-1,equalizer=f=8000:t=o:w=1:g=-2,equalizer=f=16000:t=o:w=1:g=-2.5")
        #expect(R.taste(.warm, bluetooth: true) == "volume=-2dB,equalizer=f=62.5:t=o:w=1:g=1.2,equalizer=f=125:t=o:w=1:g=1.5,equalizer=f=250:t=o:w=1:g=0.9,equalizer=f=4000:t=o:w=1:g=-1,equalizer=f=8000:t=o:w=1:g=-2,equalizer=f=16000:t=o:w=1:g=-2.5")
    }

    @Test func nightMildAndStrongMatchTheTableAndMediumIsBetween() {
        #expect(R.night(.light) == "acompressor=threshold=0.063:ratio=2.5:attack=20:release=300:knee=3:makeup=1.8")
        #expect(R.night(.strong) == "acompressor=threshold=0.03:ratio=5:attack=10:release=250:knee=3:makeup=3.2")
        #expect(R.night(.medium) == "acompressor=threshold=0.045:ratio=3.5:attack=15:release=275:knee=3:makeup=2.4")
        // Every parameter of medium lies between the two measured variants.
        func values(_ s: String) -> [Double] { s.dropFirst("acompressor=".count).split(separator: ":").compactMap { Double($0.split(separator: "=")[1]) } }
        let light = values(R.night(.light)), medium = values(R.night(.medium)), strong = values(R.night(.strong))
        for index in light.indices {
            #expect(medium[index] >= min(light[index], strong[index]) && medium[index] <= max(light[index], strong[index]), "parameter \(index)")
        }
    }

    @Test func voiceMediumIsTheTableRecipeAndTheOthersScaleIt() {
        #expect(R.voice(.medium) == "volume=-3.5dB,equalizer=f=150:t=o:w=1.5:g=-2,equalizer=f=1000:t=o:w=1:g=1.5,equalizer=f=2800:t=o:w=1:g=3,acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2")
        #expect(R.voice(.light) == "volume=-2dB,equalizer=f=150:t=o:w=1.5:g=-1.2,equalizer=f=1000:t=o:w=1:g=0.9,equalizer=f=2800:t=o:w=1:g=1.8,acompressor=threshold=0.14:ratio=1.4:attack=15:release=200:knee=4:makeup=1.1")
        #expect(R.voice(.strong) == "volume=-4.5dB,equalizer=f=150:t=o:w=1.5:g=-3,equalizer=f=1000:t=o:w=1:g=2.2,equalizer=f=2800:t=o:w=1:g=4.2,acompressor=threshold=0.08:ratio=2.2:attack=15:release=200:knee=4:makeup=1.4")
    }

    @Test func dialogueFirstAndVoiceDownmixMatchTheTable() {
        #expect(R.downmix(channels: 6, .dialogueFirst) == "pan=stereo|FL=0.55*c0+0.55*c2+0.28*c4|FR=0.55*c1+0.55*c2+0.28*c5")
        #expect(R.downmix(channels: 8, .dialogueFirst) == "pan=stereo|FL=0.52*c0+0.52*c2+0.18*c4+0.18*c6|FR=0.52*c1+0.52*c2+0.18*c5+0.18*c7")
        #expect(R.downmix(channels: 6, .voice) == "pan=stereo|FL=0.45*c0+0.75*c2+0.25*c4|FR=0.45*c1+0.75*c2+0.25*c5")
        #expect(R.downmix(channels: 8, .voice) == "pan=stereo|FL=0.42*c0+0.72*c2+0.16*c4+0.16*c6|FR=0.42*c1+0.72*c2+0.16*c5+0.16*c7")
    }

    @Test func aDownmixExistsOnlyForSixAndEightChannels() {
        for channels in [1, 2, 3, 4, 5, 7, 9, 10] { #expect(R.downmix(channels: channels, .dialogueFirst) == nil && R.downmix(channels: channels, .voice) == nil) }
        #expect(R.downmix(channels: 6, .none) == nil)
    }

    @Test func loudnessLevelsMatchTheTable() {
        #expect(R.loudness(.light, bluetooth: false, sampleRate: 48000) == "dynaudnorm=f=250:g=9:p=0.9:m=8:r=0.1")
        #expect(R.loudness(.strong, bluetooth: false, sampleRate: 48000) == "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1")
        #expect(R.loudness(.precise, bluetooth: false, sampleRate: 48000) == "loudnorm=I=-18:LRA=12:TP=-2,aresample=48000")
        #expect(R.loudness(.precise, bluetooth: true, sampleRate: 48000) == "loudnorm=I=-18:LRA=12:TP=-2.5,aresample=48000")
        #expect(R.loudness(.off, bluetooth: false, sampleRate: 48000) == nil)
    }

    @Test func theLoudnessFilterReturnsTheSourceRate() {
        #expect(R.loudness(.precise, bluetooth: false, sampleRate: 44100)?.hasSuffix(",aresample=44100") == true)
        #expect(R.loudness(.precise, bluetooth: false, sampleRate: 96000)?.hasSuffix(",aresample=96000") == true)
        #expect(R.loudness(.precise, bluetooth: false, sampleRate: 0)?.hasSuffix(",aresample=48000") == true, "an unknown rate is 48 kHz")
    }

    @Test func meterAndLimiterMatchTheTable() {
        #expect(R.meter == "ebur128=metadata=1")
        #expect(R.limiter(ceiling: R.limiterCeiling) == "alimiter=limit=0.891:level=0:attack=5:release=50:latency=1")
        #expect(R.limiter(ceiling: R.limiterCeilingBluetooth) == "alimiter=limit=0.794:level=0:attack=5:release=50:latency=1")
        #expect(R.limiterCeilingBluetooth < R.limiterCeiling, "Bluetooth is the conservative ceiling")
    }

    @Test func theSpeakerCurveIsTheTablesSmallSpeakerRecipe() {
        #expect(R.deviceCurve(.builtInSpeakers) == "volume=-2.5dB,highpass=f=100:poles=2,equalizer=f=200:t=o:w=1:g=2.5,equalizer=f=3500:t=o:w=1:g=1.5")
        #expect(R.deviceCurve(.headphones) == "volume=-2dB,equalizer=f=80:t=o:w=1.5:g=2,equalizer=f=3000:t=o:w=1:g=-1.5")
        #expect(R.deviceCurve(.bluetoothHeadphones) == "volume=-1.5dB,equalizer=f=80:t=o:w=1.5:g=1.2,equalizer=f=3000:t=o:w=1:g=-1")
    }

    // MARK: Headroom: the preamp covers the measured peak boost

    /// The magnitude in dB of one RBJ peaking biquad at `hertz` (what ffmpeg's `equalizer` with `t=o` computes;
    /// the same formula reproduces the peaks audio-08 measured on the runtime: 5.3, 4.9, 3.7 and 5.9 dB).
    private func peakingResponse(_ band: R.Band, at hertz: Double, rate: Double = 48000) -> Double {
        let a = pow(10, band.gain / 40), w0 = 2 * Double.pi * band.hertz / rate
        let alpha = sin(w0) * sinh(log(2) / 2 * band.octaves * w0 / sin(w0))
        let b = [1 + alpha * a, -2 * cos(w0), 1 - alpha * a], d = [1 + alpha / a, -2 * cos(w0), 1 - alpha / a]
        let w = 2 * Double.pi * hertz / rate
        func magnitude(_ c: [Double]) -> Double {
            let re = c[0] + c[1] * cos(w) + c[2] * cos(2 * w), im = -(c[1] * sin(w) + c[2] * sin(2 * w))
            return (re * re + im * im).squareRoot()
        }
        return 20 * log10(magnitude(b) / magnitude(d))
    }

    private func peakBoost(_ bands: [R.Band]) -> Double {
        (0..<600).map { 20 * pow(10, Double($0) / 200) }.map { f in bands.map { peakingResponse($0, at: f) }.reduce(0, +) }.max() ?? 0
    }

    @Test func theResponseModelReproducesTheMeasuredPeaksOfTheResearch() {
        #expect(abs(peakBoost([.init(31.25, 4), .init(62.5, 4), .init(125, 3), .init(250, 1.5)]) - 5.3) < 0.2)
        #expect(abs(peakBoost([.init(2000, 1), .init(4000, 2.5), .init(8000, 3.5), .init(16000, 3)]) - 4.9) < 0.2)
        #expect(abs(peakBoost([.init(31.25, 5), .init(62.5, 4), .init(125, 2.5), .init(250, 1), .init(4000, 1), .init(8000, 2), .init(16000, 2)]) - 5.9) < 0.2)
    }

    @Test(arguments: AudioTasteEQ.allCases.filter { $0 != .off }, [false, true])
    func theTastePreampCoversThePeakBoost(preset: AudioTasteEQ, bluetooth: Bool) throws {
        let parsed = try #require(R.tasteBands(preset, bluetooth: bluetooth))
        let peak = peakBoost(parsed.bands)
        #expect(parsed.preamp >= peak - 0.25, "\(preset) bluetooth=\(bluetooth): preamp \(parsed.preamp) dB against a peak of \(peak) dB")
        #expect(parsed.preamp <= peak + 1.6, "the preamp is not wasteful: \(parsed.preamp) against \(peak)")
    }

    @Test func theBluetoothVariantNeverBoostsMoreThanTheWiredOne() throws {
        for preset in AudioTasteEQ.allCases where preset != .off {
            let wired = try #require(R.tasteBands(preset, bluetooth: false)), bluetooth = try #require(R.tasteBands(preset, bluetooth: true))
            #expect(peakBoost(bluetooth.bands) <= peakBoost(wired.bands) + 0.01, "\(preset)")
            #expect(bluetooth.bands.count <= wired.bands.count)
        }
    }

    @Test(arguments: [AudioDeviceCurve.headphones, .bluetoothHeadphones])
    func theHeadphoneCurvePreampCoversItsPeak(curve: AudioDeviceCurve) throws {
        let parsed = try #require(R.parseEqualizer(R.deviceCurve(curve)))
        #expect(parsed.preamp >= peakBoost(parsed.bands) - 0.25)
    }

    @Test func theBluetoothCurveIsGentlerThanTheWiredOne() throws {
        let wired = try #require(R.parseEqualizer(R.deviceCurve(.headphones))), bluetooth = try #require(R.parseEqualizer(R.deviceCurve(.bluetoothHeadphones)))
        #expect(peakBoost(bluetooth.bands) < peakBoost(wired.bands))
    }

    @Test(arguments: AudioEffectStrength.allCases)
    func theVoicePreampCoversItsPeak(strength: AudioEffectStrength) throws {
        let parsed = try #require(R.parseEqualizer(R.voice(strength)))
        #expect(parsed.preamp >= peakBoost(parsed.bands) - 0.25)
    }

    @Test func voiceStrengthsRiseInGainAndCompression() throws {
        let peaks = try AudioEffectStrength.allCases.map { peakBoost(try #require(R.parseEqualizer(R.voice($0))).bands) }
        #expect(peaks[0] < peaks[1] && peaks[1] < peaks[2])
    }

    // MARK: Rules every recipe keeps

    private var everyGraph: [(name: String, graph: String)] {
        var graphs: [(String, String)] = [("meter", R.meter), ("limiter", R.limiter(ceiling: R.limiterCeiling)), ("limiterBT", R.limiter(ceiling: R.limiterCeilingBluetooth))]
        for preset in AudioTasteEQ.allCases { for bt in [false, true] { if let g = R.taste(preset, bluetooth: bt) { graphs.append(("taste \(preset) \(bt)", g)) } } }
        for curve in [AudioDeviceCurve.builtInSpeakers, .headphones, .bluetoothHeadphones] { graphs.append(("curve \(curve)", R.deviceCurve(curve))) }
        for s in AudioEffectStrength.allCases { graphs.append(("night \(s)", R.night(s))); graphs.append(("voice \(s)", R.voice(s))) }
        for l in [AudioLoudnessStrategy.light, .strong, .precise] { for bt in [false, true] { graphs.append(("loudness \(l) \(bt)", R.loudness(l, bluetooth: bt, sampleRate: 48000) ?? "")) } }
        for n in [6, 8] { for k in [AudioDownmixKind.dialogueFirst, .voice] { graphs.append(("downmix \(n) \(k)", R.downmix(channels: n, k) ?? "")) } }
        return graphs
    }

    @Test func noRecipeUsesAFilterThatShiftsTheContent() {
        for (name, graph) in everyGraph {
            for forbidden in ["superequalizer", "firequalizer", "dialoguenhance", "acrystalizer"] { #expect(!graph.contains(forbidden), "\(name) uses \(forbidden)") }
            #expect(!graph.isEmpty, Comment(rawValue: name))
        }
    }

    @Test func everyLimiterHasLevelZeroAndNoLatency() {
        for graph in everyGraph.map(\.graph) where graph.hasPrefix("alimiter") { #expect(graph.contains(":level=0:") && graph.hasSuffix(":latency=1")) }
    }

    @Test func noRecipeShiftsTheContentAndTheLedgerKnowsIt() {
        for label in AudioChainLabel.allCases { #expect(R.contentShift(of: label) == 0, "\(label)") }
    }

    @Test func numbersAreWrittenWithADotAndNoTrailingZeros() {
        #expect(R.num(4) == "4" && R.num(1.5) == "1.5" && R.num(31.25) == "31.25" && R.num(0.794) == "0.794" && R.num(-2) == "-2")
        #expect(R.num(16000) == "16000" && R.num(0.0005) == "0.0005")
    }

    // MARK: Surround text

    @Test func sofalizerEscapesThePathAndRunsInTheFrequencyDomain() {
        #expect(R.sofalizer(channels: 6, sofaPath: "/data/a.sofa") == "sofalizer=sofa=/data/a.sofa:type=freq:gain=13.2:lfegain=-6")
        #expect(R.sofalizer(channels: 8, sofaPath: "/data/a.sofa") == "sofalizer=sofa=/data/a.sofa:type=freq:gain=18.7:lfegain=-6")
        #expect(R.sofalizer(channels: 6, sofaPath: "/data/a.sofa", sampleRate: 44100) == "sofalizer=sofa=/data/a.sofa:type=freq:gain=13.2:lfegain=-6,aformat=sample_rates=44100:channel_layouts=stereo")
        let escaped = R.sofalizer(channels: 6, sofaPath: "/my data/it's [1].sofa")
        #expect(escaped.hasPrefix("sofalizer=sofa=") && escaped.hasSuffix(":lfegain=-6"))
        #expect(escaped.contains("\\\\\\'") && escaped.contains("\\[1\\]"), "quote and brackets pass both escaping levels: \(escaped)")
    }

    @Test func theHeadphoneFallbackReadsTheHRIRInsideTheGraph() throws {
        let five = try #require(R.headphoneFallback(channels: 6, hrirPath: "/data/hrir51.wav"))
        #expect(five.hasPrefix("amovie=filename=/data/hrir51.wav[h];[in]aresample=48000[a];[a][h]headphone=map=FL|FR|FC|LFE|BL|BR:hrir=multich:gain="))
        let seven = try #require(R.headphoneFallback(channels: 8, hrirPath: "/data/hrir71.wav"))
        #expect(seven.contains("map=FL|FR|FC|LFE|BL|BR|SL|SR:hrir=multich"))
        #expect(R.headphoneFallback(channels: 2, hrirPath: "/x.wav") == nil && R.headphoneFallback(channels: 5, hrirPath: "/x.wav") == nil)
    }

    @Test func aFallbackGraphWithBracketsIsWrittenWithLengthQuoting() throws {
        let graph = try #require(R.headphoneFallback(channels: 6, hrirPath: "/data/hrir51.wav"))
        var chain = AudioFilterChain()
        chain.set(.sur, graph: graph)
        let rendered = chain.render(base: "")
        #expect(rendered.hasPrefix("@sur:lavfi=%\(graph.utf8.count)%amovie="), "pad labels need the byte-length form")
    }
}
