import Foundation

// The filter recipes of the audio-effect feature: one function per labelled instance that renders its ffmpeg
// graph (the text inside `@label:lavfi=[...]`) from typed parameters. Every number comes from the parameter
// table of lab/impl/audio-08-filter-recipes.md section 9 unless a comment says it was derived here. Pure: no
// mpv, no AppKit. The tests pin the rendered text and run each graph through the real libmpv.
//
// Rules the recipes keep (audio-08): no filter that shifts the content in time (`superequalizer`,
// `firequalizer`, `dialoguenhance` are never used), `alimiter` always with `level=0` and `latency=1`, an
// equaliser preamp that covers its own peak boost, and a loudness filter that returns the sample rate.

/// Which dialogue-first stereo downmix `@dmx` uses for a 5.1 or 7.1 source.
public enum AudioDownmixKind: String, Equatable, Sendable {
    case none
    /// The centre at front level, the surrounds 6 dB below the fronts, LFE dropped.
    case dialogueFirst
    /// The centre 4.4 dB above the fronts (the multichannel half of the voice emphasis).
    case voice
}

/// The loudness strategy the user sees as 轻 / 强 / 精确 (off: none).
public enum AudioLoudnessStrategy: String, Equatable, Sendable {
    case off, light, strong, precise
}

/// The class curve of `@dev`.
public enum AudioDeviceCurve: String, Equatable, Sendable {
    case builtInSpeakers, headphones, bluetoothHeadphones
}

public enum AudioEffectRecipes {
    // MARK: Number formatting

    /// `4`, `1.5`, `31.25`, `0.794`: no trailing zeros, always a dot.
    static func num(_ value: Double) -> String { String(format: "%g", value) }

    /// One peaking band: centre frequency in Hz, gain in dB and width in octaves (`t=o`).
    struct Band: Equatable {
        var hertz: Double, gain: Double, octaves: Double
        init(_ hertz: Double, _ gain: Double, octaves: Double = 1) { self.hertz = hertz; self.gain = gain; self.octaves = octaves }
        var fragment: String { "equalizer=f=\(AudioEffectRecipes.num(hertz)):t=o:w=\(AudioEffectRecipes.num(octaves)):g=\(AudioEffectRecipes.num(gain))" }
    }

    /// `volume=-<preamp>dB` then the bands. The preamp offsets the boost so a full-scale sine cannot pass 0 dBFS.
    static func equalizer(preamp: Double, _ bands: [Band]) -> String {
        (["volume=-\(num(preamp))dB"] + bands.map(\.fragment)).joined(separator: ",")
    }

    // MARK: Limiter and meter

    /// The format pin written in front of the first stateful instance (`AudioFilterChain.formatPinEntry`): one fixed sample format.
    public static let formatPin = "aformat=sample_fmts=fltp"

    /// -1 dBFS sample peak (wired and speakers).
    public static let limiterCeiling = 0.891
    /// -2 dBFS sample peak: the Bluetooth ceiling. Lossy re-encoding adds about 0.3 dB at 256 kbit/s and up to
    /// 1.25 dB at 128 kbit/s (audio-08 section 6.1), so -2 dBFS stays below 0 dBFS after the codec.
    public static let limiterCeilingBluetooth = 0.794

    /// The final limiter. `level=0` is mandatory (the default would auto-level back to 0 dB) and `latency=1`
    /// removes the 5 ms content shift.
    public static func limiter(ceiling: Double) -> String {
        "alimiter=limit=\(num(ceiling)):level=0:attack=5:release=50:latency=1"
    }

    /// The loudness meter, a pass-through that tags every 100 ms frame (`lavfi.r128.M`, `.S`, `.I`, `.LRA`).
    public static let meter = "ebur128=metadata=1"

    // MARK: Night (acompressor)

    /// Night compression. light and strong are the two measured variants of audio-08 section 2.2; medium is
    /// the midpoint between them in dB (threshold -27 dBFS, makeup 7.6 dB), derived for this feature and
    /// checked to lie between them on a stepped signal. Every variant has no content shift.
    public static func night(_ strength: AudioEffectStrength) -> String {
        switch strength {
        case .light: return "acompressor=threshold=0.063:ratio=2.5:attack=20:release=300:knee=3:makeup=1.8"
        case .medium: return "acompressor=threshold=0.045:ratio=3.5:attack=15:release=275:knee=3:makeup=2.4"
        case .strong: return "acompressor=threshold=0.03:ratio=5:attack=10:release=250:knee=3:makeup=3.2"
        }
    }

    // MARK: Voice (EQ and gentle compression; never dialoguenhance)

    /// Voice emphasis for stereo: the mid band that carries intelligibility, then a gentle compressor.
    /// medium is the audio-08 recipe (section 3.3); light and strong scale its gains by about 0.6 and 1.4
    /// (derived for this feature, preamps from the measured peak boost).
    public static func voice(_ strength: AudioEffectStrength) -> String {
        let eq: String, compressor: String
        switch strength {
        case .light:
            eq = equalizer(preamp: 2, [Band(150, -1.2, octaves: 1.5), Band(1000, 0.9), Band(2800, 1.8)])
            compressor = "acompressor=threshold=0.14:ratio=1.4:attack=15:release=200:knee=4:makeup=1.1"
        case .medium:
            eq = equalizer(preamp: 3.5, [Band(150, -2, octaves: 1.5), Band(1000, 1.5), Band(2800, 3)])
            compressor = "acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2"
        case .strong:
            eq = equalizer(preamp: 4.5, [Band(150, -3, octaves: 1.5), Band(1000, 2.2), Band(2800, 4.2)])
            compressor = "acompressor=threshold=0.08:ratio=2.2:attack=15:release=200:knee=4:makeup=1.4"
        }
        return eq + "," + compressor
    }

    // MARK: Downmix (pan; channel indices so 5.1 and 5.1(side) share one text)

    /// The stereo downmix of a 6- or 8-channel source; nil for any other count (mpv's own downmix applies).
    /// c4/c5 are the back or side pair, c6/c7 the side pair of 7.1.
    public static func downmix(channels: Int, _ kind: AudioDownmixKind) -> String? {
        switch (channels, kind) {
        case (_, .none): return nil
        case (6, .dialogueFirst): return pan(front: 0.55, centre: 0.55, rear: [0.28])
        case (6, .voice): return pan(front: 0.45, centre: 0.75, rear: [0.25])
        case (8, .dialogueFirst): return pan(front: 0.52, centre: 0.52, rear: [0.18, 0.18])
        case (8, .voice): return pan(front: 0.42, centre: 0.72, rear: [0.16, 0.16])
        default: return nil
        }
    }

    private static func pan(front: Double, centre: Double, rear: [Double]) -> String {
        func side(_ frontIndex: Int, _ rearIndexes: [Int]) -> String {
            var terms = ["\(num(front))*c\(frontIndex)", "\(num(centre))*c2"]
            for (weight, index) in zip(rear, rearIndexes) { terms.append("\(num(weight))*c\(index)") }
            return terms.joined(separator: "+")
        }
        return "pan=stereo|FL=\(side(0, [4, 6]))|FR=\(side(1, [5, 7]))"
    }

    // MARK: Loudness

    /// The nominal listening level the loudness recipes aim at, in LUFS. loudnorm targets it exactly; the
    /// `dynaudnorm` sets settle within a few LU of it (-18 to -22 on the stepped test signal, audio-08 4.4).
    public static let nominalTargetLUFS = -18.0

    /// 轻 and 强 are the following normaliser (`dynaudnorm`), usable on files and live streams; 精确 is
    /// `loudnorm` (one pass, dynamic mode), files only. `loudnorm` upsamples to 192 kHz, so the graph ends with
    /// `aresample` back to `sampleRate` and a toggle never re-opens the audio output. Bluetooth lowers the
    /// true-peak ceiling by 0.5 dB.
    public static func loudness(_ strategy: AudioLoudnessStrategy, bluetooth: Bool, sampleRate: Int) -> String? {
        switch strategy {
        case .off: return nil
        case .light: return "dynaudnorm=f=250:g=9:p=0.9:m=8:r=0.1"
        case .strong: return "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1"
        case .precise:
            return "loudnorm=I=\(num(nominalTargetLUFS)):LRA=12:TP=\(bluetooth ? "-2.5" : "-2"),aresample=\(sampleRate > 0 ? sampleRate : 48000)"
        }
    }

    // MARK: Taste equaliser (@eq)

    /// The four taste presets of the custom mode. Gains in dB at the one-octave bands; the Bluetooth variants
    /// scale positive gains by about 0.6, drop the top band and use a smaller boost and a matching preamp
    /// (audio-08 section 1.3). 低音加强, 明亮 and 影院 are the table's bass boost, treble boost and loudness
    /// contour; 温暖 is derived here (a low-mid lift and a gentle treble roll-off, preamp from its measured peak).
    public static func taste(_ preset: AudioTasteEQ, bluetooth: Bool) -> String? {
        switch preset {
        case .off: return nil
        case .bassBoost:
            return bluetooth ? equalizer(preamp: 3.5, [Band(31.25, 2.5), Band(62.5, 2.5), Band(125, 2), Band(250, 1)])
                             : equalizer(preamp: 5.5, [Band(31.25, 4), Band(62.5, 4), Band(125, 3), Band(250, 1.5)])
        case .bright:
            return bluetooth ? equalizer(preamp: 2.5, [Band(2000, 0.5), Band(4000, 1.5), Band(8000, 2)])
                             : equalizer(preamp: 5, [Band(2000, 1), Band(4000, 2.5), Band(8000, 3.5), Band(16000, 3)])
        case .warm:
            return bluetooth ? equalizer(preamp: 2, [Band(62.5, 1.2), Band(125, 1.5), Band(250, 0.9), Band(4000, -1), Band(8000, -2), Band(16000, -2.5)])
                             : equalizer(preamp: 3.5, [Band(62.5, 2), Band(125, 2.5), Band(250, 1.5), Band(4000, -1), Band(8000, -2), Band(16000, -2.5)])
        case .cinema:
            return bluetooth ? equalizer(preamp: 5, [Band(31.25, 4), Band(62.5, 3), Band(125, 2), Band(250, 0.5), Band(4000, 0.5), Band(8000, 1.5)])
                             : equalizer(preamp: 6, [Band(31.25, 5), Band(62.5, 4), Band(125, 2.5), Band(250, 1), Band(4000, 1), Band(8000, 2), Band(16000, 2)])
        }
    }

    /// The preamp and bands behind `taste`, for the tests that check headroom.
    static func tasteBands(_ preset: AudioTasteEQ, bluetooth: Bool) -> (preamp: Double, bands: [Band])? {
        guard let text = taste(preset, bluetooth: bluetooth) else { return nil }
        return parseEqualizer(text)
    }

    // MARK: Device class curves (@dev)

    /// The own conservative curves of 按设备校正 (no third-party data): the table's small-speaker curve for the
    /// built-in speakers (a cleanup, not a measured MacBook curve); for headphones a little low-end body and a
    /// dip at the 3 kHz ear-gain region, smaller on Bluetooth. The headphone numbers are engineering judgement
    /// (audio-spec section 8 allows class curves only); the preamps cover the measured peak.
    public static func deviceCurve(_ curve: AudioDeviceCurve) -> String {
        switch curve {
        case .builtInSpeakers:
            return "volume=-2.5dB,highpass=f=100:poles=2,equalizer=f=200:t=o:w=1:g=2.5,equalizer=f=3500:t=o:w=1:g=1.5"
        case .headphones:
            return equalizer(preamp: 2, [Band(80, 2, octaves: 1.5), Band(3000, -1.5)])
        case .bluetoothHeadphones:
            return equalizer(preamp: 1.5, [Band(80, 1.2, octaves: 1.5), Band(3000, -1)])
        }
    }

    /// Reads back the `volume` preamp and `equalizer` bands of a graph written by `equalizer(preamp:_:)`.
    static func parseEqualizer(_ graph: String) -> (preamp: Double, bands: [Band])? {
        var preamp = 0.0, bands: [Band] = []
        for part in graph.split(separator: ",") {
            if part.hasPrefix("volume=-"), part.hasSuffix("dB"), let v = Double(part.dropFirst(8).dropLast(2)) { preamp = v }
            if part.hasPrefix("equalizer=") {
                var values: [String: Double] = [:]
                for field in part.dropFirst(10).split(separator: ":") {
                    let pair = field.split(separator: "=")
                    if pair.count == 2, let v = Double(pair[1]) { values[String(pair[0])] = v }
                }
                if let f = values["f"], let g = values["g"], let w = values["w"] { bands.append(Band(f, g, octaves: w)) }
            }
        }
        return bands.isEmpty ? nil : (preamp, bands)
    }

    // MARK: Headphone surround (@sur)

    /// Makeup gain of the `sofalizer` instance in dB. Like `headphone`, `sofalizer` takes 3 dB off per input
    /// channel. These values bring centre-only speech through the bundled data file (audio-spec 12.4a) to within
    /// 1 dB of the dialogue-first downmix: at 0 dB the filter came out 13.15 dB (5.1) and 18.65 dB (7.1) below it,
    /// measured on the runtime that has `sofalizer` by `AudioSurroundNativeTests`, which repeats the measurement
    /// whenever such a runtime and the data file are present. They belong to that data file: another file needs
    /// another measurement.
    public static func sofalizerGainDB(channels: Int) -> Double { channels == 8 ? 18.7 : 13.2 }

    /// Makeup gain of the `headphone` fallback in dB. `headphone` takes 3 dB off per input channel (-18 dB for
    /// 5.1, -24 dB for 7.1, audio-09 3.1). These values bring a centre-only signal through a unit-peak HRIR to
    /// within about 1 dB of the dialogue-first downmix (-5.2 dB for 5.1, -5.7 dB for 7.1); measured with a
    /// synthetic unit-impulse HRIR in `AudioEffectRecipeNativeTests`, to be re-checked with the real data.
    public static func headphoneFallbackGainDB(channels: Int) -> Double { channels == 8 ? 18.3 : 12.8 }

    /// The LFE channel is not convolved by either filter: it is scaled and added to both ears. The dialogue-first
    /// downmix drops it, so on headphones it is brought in 6 dB below the level the same signal gets as centre-channel
    /// speech (measured with the `headphone` fallback: the makeup gain that levels speech applies to the LFE path as
    /// well, so the figure is relative to speech, not to the input), where it adds body without competing with speech
    /// (audio-08 section 2.3 suggests "a small LFE feed"). An engineering judgement for a listening test.
    public static let surroundLFEGainDB = -6.0

    /// The end of every surround graph: stereo (both filters render two ears, so this is a guard that costs nothing)
    /// at the sample rate the rest of the chain works at. `sofalizer` answers at the data file's rate and `headphone`
    /// at 48 kHz, so without this a 44.1 kHz source would reach the output at another rate than with the surround
    /// switched off, and the output would be opened again when it is toggled (audio-spec section 2).
    static func surroundTail(sampleRate: Int?) -> String {
        guard let sampleRate, sampleRate > 0 else { return "" }
        return ",aformat=sample_rates=\(sampleRate):channel_layouts=stereo"
    }

    /// `sofalizer` with the SOFA file at `sofaPath` (frequency domain: about a tenth of the CPU of the time
    /// domain, audio-09 3.4). The path goes through the two escaping levels of an ffmpeg graph. `sampleRate` is
    /// the rate of the content (the rate the chain keeps); nil leaves the filter's own rate. `channels` is the
    /// channel count of the content (6 or 8), which sets the makeup gain.
    public static func sofalizer(channels: Int, sofaPath: String, sampleRate: Int? = nil) -> String {
        let options = [AudioFilterGraph.option("sofa", sofaPath), "type=freq", "gain=\(num(sofalizerGainDB(channels: channels)))",
                       "lfegain=\(num(surroundLFEGainDB))"]
        return "sofalizer=" + options.joined(separator: ":") + surroundTail(sampleRate: sampleRate)
    }

    private static func headphoneMap(channels: Int) -> String? {
        switch channels {
        case 6: return "FL|FR|FC|LFE|BL|BR"
        case 8: return "FL|FR|FC|LFE|BL|BR|SL|SR"
        default: return nil
        }
    }

    /// The `headphone` fallback with one multichannel HRIR WAV (consecutive L/R pairs in FFmpeg channel order, 48 kHz):
    /// it is read by `amovie` inside the graph, the stream is brought to 48 kHz and convolved. A missing file would kill
    /// the audio of the file, so the caller checks that it exists first. nil for a layout other than 5.1/7.1.
    public static func headphoneFallback(channels: Int, hrirPath: String, sampleRate: Int? = nil) -> String? {
        guard let map = headphoneMap(channels: channels) else { return nil }
        return "amovie=\(AudioFilterGraph.option("filename", hrirPath))[h];[in]aresample=48000[a];[a][h]headphone=map=\(map):hrir=multich"
            + ":gain=\(num(headphoneFallbackGainDB(channels: channels))):lfe=\(num(surroundLFEGainDB))" + surroundTail(sampleRate: sampleRate)
    }

    /// The `headphone` fallback with one stereo HRIR WAV per speaker (`hrir=stereo`: one input pad per mapped channel,
    /// in the order of `map`). The LFE slot is given the centre file: the filter does not convolve the LFE, but it waits for
    /// a stream on every pad. `files` maps the FFmpeg channel name (`FL`, `FR`, `FC`, `BL`, `BR`, `SL`, `SR`) to a path; nil
    /// when a file the layout needs is missing or the layout is not 5.1/7.1. 5.1(side) uses the same files: `headphone`
    /// pairs by channel index, so the surround pair is whatever the BL/BR files hold.
    public static func headphoneSpeakers(channels: Int, files: [String: String], sampleRate: Int? = nil) -> String? {
        guard let map = headphoneMap(channels: channels), let required = AudioSurroundProvider.requiredSpeakers(channels: channels),
              required.allSatisfy({ files[$0] != nil }) else { return nil }
        let order = map.split(separator: "|").map(String.init)
        var sources: [String] = [], pads: [String] = []
        for (index, name) in order.enumerated() {
            let path = files[name == "LFE" ? "FC" : name]!
            sources.append("amovie=\(AudioFilterGraph.option("filename", path))[h\(index)]")
            pads.append("[h\(index)]")
        }
        return sources.joined(separator: ";") + ";[in]aresample=48000[a];[a]" + pads.joined()
            + "headphone=map=\(map):hrir=stereo:gain=\(num(headphoneFallbackGainDB(channels: channels))):lfe=\(num(surroundLFEGainDB))"
            + surroundTail(sampleRate: sampleRate)
    }

    // MARK: Delay

    /// The content shift in seconds that the recipe of `label` adds, which the delay ledger must carry. Zero for
    /// every instance: the biquad chains, `acompressor`, `pan` and `ebur128` do not shift (measured, audio-08
    /// 5.4), `alimiter` has `latency=1`, the normalisers only delay their first output (arrival latency, not a
    /// shifted timeline), and `headphone` keeps the timeline (audio-09 3.1). `sofalizer` has not been measured:
    /// its block buffering is arrival latency by construction, but the figure belongs to the surround stage.
    public static func contentShift(of label: AudioChainLabel) -> Double { 0 }
}
