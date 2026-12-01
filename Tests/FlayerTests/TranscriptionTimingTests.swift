import Foundation
import Testing
@testable import Flayer

@Suite struct TranscriptionTimingTests {
    @Test func wordTimesRemoveLeadingSilenceAndRespectTheNextCue() throws {
        let first = segment("Hello there", words: [.init(text: "Hello", start: 2, end: 2.4),
                                                   .init(text: " there", start: 2.5, end: 2.8)])
        let second = segment("Next", words: [.init(text: "Next", start: 2.9, end: 3.2)])
        let cues = TranscriptionTiming.refine([first, second])
        #expect(cues.map(\.text) == ["Hello there", "Next"])
        let hello = try #require(cues.first)
        let next = try #require(cues.last)
        #expect(hello.start == 2)
        #expect(abs(hello.end - 2.82) < 0.0001)
        #expect(next.start == 2.9)
        #expect(next.end == 3.45)
    }

    @Test func speechRegionLimitsEarlyWordStart() throws {
        let input = segment("Speech", words: [.init(text: "Speech", start: 8.6, end: 9.7, speechRegionStart: 9)])
        let cue = try #require(TranscriptionTiming.refine([input]).first)
        #expect(cue.start == 8.9)
        #expect(cue.end == 9.95)
    }

    struct ReadingCase: Sendable {
        let text: String
        let duration: Double
    }

    @Test(arguments: [ReadingCase(text: "a", duration: 1),
                      ReadingCase(text: String(repeating: "a", count: 34), duration: 2.25),
                      ReadingCase(text: String(repeating: "日本語", count: 6), duration: 2.25),
                      ReadingCase(text: String(repeating: "abc日", count: 5) + "ab日本日本", duration: 2.25),
                      ReadingCase(text: String(repeating: "w", count: 400), duration: 7)])
    func fallbackReadingTimeUsesScriptSpecificRatesAndBounds(fixture: ReadingCase) throws {
        let cue = try #require(TranscriptionTiming.refine([SubtitleCue(start: 4, end: 4, text: fixture.text)]).first)
        #expect(cue.start == 4)
        #expect(abs(cue.duration - fixture.duration) < 0.0001)
        #expect(cue.text == fixture.text)
    }

    @Test func fallbackRetainsStartsAndClipsOverlappingEnds() throws {
        let short = SubtitleCue(start: 4, end: 4.5, text: "Keep short")
        let first = SubtitleCue(start: 0, end: 0.5, text: "Reading overlap")
        let next = SubtitleCue(start: 0.6, end: 2, text: "Next cue")
        let cues = TranscriptionTiming.refine([short, first, next])
        #expect(cues.map(\.start) == [0, 0.6, 4])
        #expect(abs((try #require(cues.first)).end - 0.52) < 0.0001)
        #expect(cues.last?.end == 5)
    }

    struct OverlapCase: Sendable {
        let name: String
        let cues: [(Double, Double, String)]
        let count: Int
    }

    /// Small overlaps between coarse cues are clipped and never chain into one long cue; a large overlap that still
    /// fits one cue is joined; a large overlap that would not fit one cue is clipped instead.
    @Test(arguments: [OverlapCase(name: "latin chain of small overlaps",
                                  cues: [(0, 4, "First line of dialogue"), (3.92, 7.92, "Second line of dialogue"),
                                         (7.84, 11.84, "Third line of dialogue"), (11.76, 15.76, "Fourth line of dialogue")], count: 4),
                      OverlapCase(name: "japanese chain of small overlaps",
                                  cues: [(0, 3, "今日はとても良い天気ですね"), (2.95, 5.95, "そうですね散歩に行きましょう"),
                                         (5.9, 8.9, "はい準備をしてきます")], count: 3), // l10n-ignore: Fixture dialogue.
                      OverlapCase(name: "large overlap that fits", cues: [(0, 4, "Short one"), (1, 5, "Short two")], count: 1),
                      OverlapCase(name: "large overlap that does not fit",
                                  cues: [(0, 7, "A long first sentence that fills the cue"),
                                         (1, 8, "A long second sentence that fills the cue")], count: 2)])
    func overlappingCoarseCuesAreJoinedOnlyWhenTheOverlapIsLargeAndTheResultFits(fixture: OverlapCase) throws {
        let input = fixture.cues.map { SubtitleCue(start: $0.0, end: $0.1, text: $0.2) }
        let cues = TranscriptionTiming.refine(input)
        #expect(cues.count == fixture.count, "\(fixture.name): \(cues.map { "\($0.start)-\($0.end)" })")
        for cue in cues { #expect(cue.end > cue.start && cue.end - cue.start <= 7.0, "\(fixture.name): \(cue.start)-\(cue.end)") }
        #expect(zip(cues, cues.dropFirst()).allSatisfy { $0.end <= $1.start })
        let kept = cues.map { $0.text.replacingOccurrences(of: "\n", with: "") }.joined(separator: " ")
        for original in input { #expect(kept.contains(original.text), "\(fixture.name) lost \(original.text)") }
    }

    struct CrowdedCase: Sendable {
        let name: String
        let cues: [(Double, Double, String)]
    }

    /// A cue that the next start would clip to nothing is merged into it, and a cue without duration gets reading time.
    @Test(arguments: [CrowdedCase(name: "same start", cues: [(10, 12, "First"), (10, 13, "Second")]),
                      CrowdedCase(name: "start inside the gap", cues: [(10, 12, "First"), (10.1, 13, "Second")]),
                      CrowdedCase(name: "three at one start", cues: [(10, 12, "First"), (10, 12, "Second"), (10, 14, "Third")]),
                      CrowdedCase(name: "zero length then later", cues: [(10, 10, "First"), (11, 12, "Second")]),
                      CrowdedCase(name: "zero length last", cues: [(4, 5, "First"), (10, 10, "Second")]),
                      CrowdedCase(name: "zero length at next start", cues: [(10, 10, "First"), (10, 10, "Second")])])
    func crowdedOrZeroLengthCuesKeepPositiveDurationAndAllText(fixture: CrowdedCase) throws {
        let input = fixture.cues.map { SubtitleCue(start: $0.0, end: $0.1, text: $0.2) }
        let cues = TranscriptionTiming.refine(input)
        for cue in cues { #expect(cue.end > cue.start, "\(fixture.name): \(cue.start)-\(cue.end)") }
        let kept: [String] = cues.flatMap { $0.text.split(separator: " ").map(String.init) }
        let expected: [String] = input.flatMap { $0.text.split(separator: " ").map(String.init) }
        #expect(kept == expected, "\(fixture.name) lost or reordered text")
        #expect(zip(cues, cues.dropFirst()).allSatisfy { $0.end <= $1.start })
    }

    @Test func nextStartWithinTheGapMergesInsteadOfClippingToAnEmptyCue() throws {
        let cues = TranscriptionTiming.refine([SubtitleCue(start: 10, end: 12, text: "A"), SubtitleCue(start: 10, end: 13, text: "B")])
        let cue = try #require(cues.first)
        #expect(cues.count == 1 && cue.text == "A B" && cue.start == 10 && cue.end == 13)
    }

    @Test func zeroLengthCueIsShownForTheMinimumReadingTime() throws {
        let cue = try #require(TranscriptionTiming.refine([SubtitleCue(start: 5, end: 5, text: "Blink")]).first)
        #expect(cue.start == 5 && cue.end == 6)
    }

    enum BadTiming: Sendable, CaseIterable { case zeroLength, outOfOrder }

    @Test(arguments: BadTiming.allCases)
    func unreliableWordTimesFallBackWithoutLosingText(fixture: BadTiming) throws {
        let first = TranscriptionTiming.Word(text: "Hello", start: 10, end: 10.5)
        let second: TranscriptionTiming.Word
        switch fixture {
        case .zeroLength: second = .init(text: " world", start: 10.5, end: 10.5)
        case .outOfOrder: second = .init(text: " world", start: 7, end: 8)
        }
        let input = segment("Hello world", words: [first, second])
        let cue = try #require(TranscriptionTiming.refine([input]).first)
        #expect(cue.start == 0 && cue.end == 30)
        #expect(cue.text == "Hello world")
    }

    @Test func aSingleLongSegmentSplitsAtSentenceAndWordBoundaries() {
        let pieces = ["The", " introduction", " ends.", " This", " is", " a", " second", " line."]
        let words = pieces.enumerated().map { index, text in
            let start = Double(index) * 2 + 31
            return TranscriptionTiming.Word(text: text, start: start, end: start + 0.4)
        }
        let input = segment(pieces.joined(), end: 60, words: words)
        let cues = TranscriptionTiming.refine([input])
        #expect(cues.map(\.text) == ["The introduction ends.", "This is a second", "line."])
        #expect(cues.map(\.start) == [31, 37, 45])
        #expect(cues.allSatisfy { $0.duration <= 7 })
        #expect(cues.map(\.text).joined(separator: " ") == input.cue.text)
    }

    @Test func timedCJKCanSplitAtCharactersWithoutSplittingAnAdjacentLatinWord() {
        let pieces = Array(repeating: "日", count: 39) + ["language", "本", "語", "文"]
        let words = pieces.enumerated().map { index, text in
            let start = Double(index) / 10
            return TranscriptionTiming.Word(text: text, start: start, end: start + 0.07)
        }
        let input = segment(pieces.joined(), words: words)
        let cues = TranscriptionTiming.refine([input])
        #expect(cues.map(\.text) == [String(repeating: "日", count: 20) + "\n" + String(repeating: "日", count: 19), "language本語文"])
        #expect(cues.map(\.text).joined().replacingOccurrences(of: "\n", with: "") == input.cue.text)
    }

    @Test(arguments: ["。", "！", "？", "、", " "])
    func cjkSplittingPrefersPunctuationOrSpaceAndFitsTwoLines(boundary: String) throws {
        let pieces = Array(repeating: "日", count: 30) + [boundary] + Array(repeating: "本", count: 22)
        let words = pieces.enumerated().map { index, text in
            let start = Double(index) / 10
            return TranscriptionTiming.Word(text: text, start: start, end: start + 0.07)
        }
        let result = TranscriptionTiming.process([segment(pieces.joined(), words: words)])
        let first = try #require(result.cues.first)
        #expect(first.text.replacingOccurrences(of: "\n", with: "") == String(repeating: "日", count: 30) + (boundary == " " ? "" : boundary))
        #expect(result.cues.count == 2)
        #expect(result.coarseTimingCues == 0)
        #expect(result.cues.allSatisfy { cue in
            let lines = cue.text.split(separator: "\n")
            return lines.count <= 2 && lines.allSatisfy { $0.count <= 20 } && cue.duration <= 5
        })
    }

    @Test(arguments: [5.0, 9.0, 23.0])
    func coarseCJKPreservesSegmentEndWhileSplitting(textDuration: Double) throws {
        let text = String(repeating: "日", count: 20)
        let source = SubtitleCue(start: 4, end: 4 + textDuration, text: text)
        let result = TranscriptionTiming.process([.init(cue: source)])
        #expect(result.cues.first?.start == source.start)
        #expect(result.cues.last?.end == source.end)
        #expect(result.cues.allSatisfy { $0.duration <= 5 })
        #expect(result.cues.map(\.text).joined() == text)
        #expect(result.coarseTimingCues == result.cues.count)
    }

    struct FilterCase: Sendable {
        let quality: TranscriptionQuality
        let language: String
        let phrase: String
        let probabilities: [Double?]
        let speech: [ClosedRange<Double>]?
        let keptIDs: [Int]
    }

    @Test(arguments: [
        FilterCase(quality: .balanced, language: "en", phrase: "Thank you for watching!", probabilities: [0.9], speech: nil, keptIDs: [0]),
        FilterCase(quality: .balanced, language: "en", phrase: "Thank you for watching!", probabilities: [0.1], speech: [0...0.8], keptIDs: []),
        FilterCase(quality: .precise, language: "ja", phrase: "ご視聴ありがとうございました。", probabilities: [nil], speech: [2...3], keptIDs: []),
        FilterCase(quality: .precise, language: "en", phrase: "ご視聴ありがとうございました。", probabilities: [0.1], speech: [2...3], keptIDs: [0]),
        FilterCase(quality: .precise, language: "en", phrase: "The same line", probabilities: [0.1, 0.1, 0.1], speech: nil, keptIDs: [0, 1]),
        FilterCase(quality: .balanced, language: "en", phrase: "The same line", probabilities: [nil, nil, nil], speech: nil, keptIDs: [0, 1, 2]),
        FilterCase(quality: .balanced, language: "en", phrase: "The same line", probabilities: [0.9, 0.9, 0.9], speech: [0...6], keptIDs: [0, 1, 2]),
        FilterCase(quality: .balanced, language: "en", phrase: "The same line", probabilities: [0.9, 0.9, 0.9], speech: [0...3], keptIDs: [0, 1]),
        FilterCase(quality: .fast, language: "en", phrase: "Thank you for watching!", probabilities: [0.1, 0.1, 0.1], speech: [], keptIDs: [0, 1, 2]),
    ])
    func filteringRequiresAcousticOrTokenEvidenceAndFastBypassesIt(fixture: FilterCase) {
        let segments = fixture.probabilities.enumerated().map { index, probability in
            let start = Double(index * 2)
            return TranscriptionTiming.Segment(cue: .init(id: index, start: start, end: start + 0.8, text: fixture.phrase),
                                               tokenProbability: probability)
        }
        if fixture.quality != .fast {
            let kept = TranscriptionTiming.filter(segments, language: fixture.language, speechRegions: fixture.speech)
            #expect(kept.map(\.cue.id) == fixture.keptIDs)
        }
        let result = TranscriptionTiming.process(segments, quality: fixture.quality, language: fixture.language, speechRegions: fixture.speech)
        #expect(result.cues.count == fixture.keptIDs.count)
        #expect(result.removedCues == segments.count - fixture.keptIDs.count)
    }

    @Test(arguments: [false, true])
    func aTinyFragmentMergesOnEitherSideOfAnAdjacentCue(isFirst: Bool) throws {
        let first = SubtitleCue(start: 0, end: isFirst ? 0.2 : 1, text: "Start")
        let second = SubtitleCue(start: first.end + 0.1, end: isFirst ? 1 : 1.3, text: "end")
        let merged = TranscriptionTiming.refine([first, second])
        #expect(merged.count == 1)
        #expect(merged.first?.text == "Start end")
        #expect(merged.first?.start == first.start)
        #expect(merged.first?.end == second.end)
        let distant = SubtitleCue(start: second.start + 1, end: second.end + 1, text: second.text)
        #expect(TranscriptionTiming.refine([first, distant]).count == 2)
    }

    @Test func tokenJSONReassemblesSubwordsAndMapsVADTimesBackToOriginalAudio() throws {
        let cue = SubtitleCue(start: 0, end: 30, text: "An extraordinary day!")
        let segments = WhisperTimingOutput.segments([cue], json: Self.json, vadDiagnostics: Self.vad)
        let words = try #require(segments.first).words
        #expect(words.map(\.text) == [" An", " extraordinary", " day!"])
        #expect(words.map(\.start) == [10.5, 11, 20.5])
        #expect(words.map(\.speechRegionStart) == [10, 10, 20])
        let cues = TranscriptionTiming.refine(segments)
        #expect(cues.map(\.text) == ["An extraordinary", "day!"])
        #expect(cues.map(\.start) == [10.5, 20.5])
    }

    @Test func missingVADMappingOrJSONMismatchKeepsTheSRTCues() throws {
        let cue = SubtitleCue(start: 0, end: 30, text: "An extraordinary day!")
        let noMapping = WhisperTimingOutput.segments([cue], json: Self.json, vadDiagnostics: "older diagnostics")
        #expect(noMapping.first?.words.isEmpty == true)
        let otherText = SubtitleCue(start: 0, end: 30, text: "Different SRT text")
        let mismatch = WhisperTimingOutput.segments([otherText], json: Self.json)
        #expect(mismatch.first?.cue == otherText && mismatch.first?.words.isEmpty == true)
        let malformed = WhisperTimingOutput.segments([cue], json: Data("not JSON".utf8))
        #expect(malformed.first?.words.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func tokenDTWMapsVADStartsAndFallsBackPerCueWhenOffsetsRegress(badDTW: Bool) throws {
        let cue = SubtitleCue(start: 0, end: 30, text: "An extraordinary day!")
        let fixture = String(decoding: Self.json, as: UTF8.self)
        let data = badDTW ? Data(fixture.replacingOccurrences(of: "\"t_dtw\":125.0", with: "\"t_dtw\":99.0").utf8) : Self.json
        let input = WhisperTimingOutput.segments([cue], json: data, vadDiagnostics: Self.vad, useDTW: true)
        let timed = try #require(input.first)
        #expect(abs((try #require(timed.tokenProbability)) - 0.25) < 0.0001)
        #expect(timed.words.map(\.start) == [10.5, 11, 20.5])
        #expect(abs((try #require(timed.words.first)).end - (badDTW ? 10.8 : 11)) < 0.0001)
        #expect(abs((try #require(timed.words.last)).end - (badDTW ? 20.6 : 20.8)) < 0.0001)
    }

    @Test(arguments: [false, true])
    func scriptedWhisperUsesTokenOutputOnlyWhenTheHelperAdvertisesIt(fullJSON: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Timing-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = folder.appendingPathComponent("model.bin")
        let wav = folder.appendingPathComponent("fixture.wav")
        let helper = folder.appendingPathComponent("whisper-cli")
        try Data([0]).write(to: model)
        try Data([0]).write(to: wav)
        let capability = fullJSON ? "-ojf, --output-json-full" : "-oj, --output-json"
        let json = String(decoding: Self.json, as: UTF8.self)
        let body = """
        #!/bin/sh
        export HOME="${0%/*}"
        if [ "$1" = "--help" ]; then
          printf '%s\\n' '\(capability)' >&2
          exit 0
        fi
        want_json=0
        out=''
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --output-file) shift; out="$1" ;;
            --output-json-full) want_json=1 ;;
          esac
          shift
        done
        [ "$want_json" -eq \(fullJSON ? 1 : 0) ] || exit 1
        [ -n "$out" ] || exit 1
        printf '1\\n00:00:00,000 --> 00:00:30,000\\nAn extraordinary day!\\n' > "$out.srt"
        if [ "$want_json" -eq 1 ]; then
        /bin/cat <<'FIXTURE' > "$out.json"
        \(json)
        FIXTURE
        fi
        """
        try body.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let transcriber = WhisperCLITranscriber(modelURL: model, executableURL: helper, ffmpegURL: helper, vad: .disabled,
                                                vadResolver: nil, scratchDirectory: folder)
        let output = try await transcriber.transcribe(audioURL: wav, language: "en", progress: nil)
        let cue = try #require(output.first)
        #expect(output.count == 1)
        #expect(cue.text == "An extraordinary day!")
        #expect(cue.start == (fullJSON ? 0.5 : 0))
        #expect(abs(cue.end - (fullJSON ? 3.55 : 30)) < 0.0001)
        let summary = try #require(transcriber.lastRunSummary)
        #expect(summary.coarseTimingCues == (fullJSON ? 0 : 1))
        #expect(summary.removedCues == 0 && !summary.vadRequested && !summary.vadRan && !summary.dtwRequested && !summary.dtwRan)
    }

    private func segment(_ text: String, end: Double = 30, words: [TranscriptionTiming.Word]) -> TranscriptionTiming.Segment {
        .init(cue: SubtitleCue(start: 0, end: end, text: text), words: words)
    }

    private static let vad = """
    whisper_vad: vad_segment_info: orig_start: 10.00, orig_end: 12.50, vad_start: 0.00, vad_end: 2.50
    whisper_vad: vad_segment_info: orig_start: 20.00, orig_end: 23.00, vad_start: 2.70, vad_end: 5.70
    """

    private static let json = Data(#"""
    {
      "model": { "multilingual": false },
      "transcription": [{
        "text": " An extraordinary day!", "offsets": { "from": 0, "to": 30000 },
        "tokens": [
          {"text":"[_BEG_]","id":50363},
          {"text":" An","id":1,"p":0.31,"t_dtw":50.0,"offsets":{"from":500,"to":800}},
          {"text":" extra","id":2,"p":0.25,"t_dtw":100.0,"offsets":{"from":1000,"to":1200}},
          {"text":"ordinary","id":3,"p":0.24,"t_dtw":125.0,"offsets":{"from":1200,"to":1600}},
          {"text":" day","id":4,"p":0.21,"t_dtw":320.0,"offsets":{"from":3200,"to":3300}},
          {"text":"!","id":5,"p":0.24,"t_dtw":330.0,"offsets":{"from":3300,"to":3300}},
          {"text":"[_EOT_]","id":50256,"p":0.99,"t_dtw":350.0}
        ]
      }]
    }
    """#.utf8)
}

@Suite struct WhisperCLIQualityTests {
    struct ArgumentCase: Sendable {
        let quality: TranscriptionQuality
        let options: [String]
        let silenceMilliseconds: String
        let threshold: String
    }

    @Test(arguments: [
        ArgumentCase(quality: .fast, options: [], silenceMilliseconds: "300", threshold: "0.5"),
        ArgumentCase(quality: .balanced, options: ["--suppress-nst"], silenceMilliseconds: "400", threshold: "0.4"),
        ArgumentCase(quality: .precise, options: ["--suppress-nst", "--max-context", "0"], silenceMilliseconds: "400", threshold: "0.35"),
    ])
    func exactArgumentsForEveryQuality(fixture: ArgumentCase) {
        let common = ["--model", "/fixture/model.bin", "--file", "/fixture/audio.wav", "--language", "ja",
                      "--output-srt", "--output-file", "/fixture/out", "--output-json-full", "--no-gpu"]
        let vad = ["--vad", "--vad-model", "/fixture/vad.bin", "--vad-speech-pad-ms", "200",
                   "--vad-min-silence-duration-ms", fixture.silenceMilliseconds, "--vad-min-speech-duration-ms", "150",
                   "--vad-threshold", fixture.threshold, "--vad-max-speech-duration-s", "30"]
        let args = WhisperCLITranscriber.arguments(modelPath: "/fixture/model.bin", audioPath: "/fixture/audio.wav",
            language: "ja", outputBase: "/fixture/out", useGPU: false, vadModelPath: "/fixture/vad.bin",
            fullJSON: true, quality: fixture.quality, initialPrompt: "Aoi Tanaka")
        #expect(args == common + fixture.options + vad + ["--prompt", "Aoi Tanaka"])
        let noVAD = WhisperCLITranscriber.arguments(modelPath: "/fixture/model.bin", audioPath: "/fixture/audio.wav",
            language: "ja", outputBase: "/fixture/out", useGPU: false, vadModelPath: nil, fullJSON: true, quality: fixture.quality)
        #expect(noVAD == common + fixture.options)
    }

    @Test func dtwRequiresTheEnabledQualityARecognizedModelAndFullJSON() throws {
        let official = try #require(WhisperModelCatalog.entries.first { $0.fileName == "ggml-large-v3-turbo-q5_0.bin" })
        let specialized = try #require(WhisperModelCatalog.entries.first { $0.fileName == "ggml-distil-large-v3.5.bin" })
        #expect(WhisperCLITranscriber.dtwPreset(for: official, quality: .precise, fullJSON: true, enabledQuality: nil) == nil)
        #expect(WhisperCLITranscriber.dtwPreset(for: official, quality: .balanced, fullJSON: true, enabledQuality: .precise) == nil)
        #expect(WhisperCLITranscriber.dtwPreset(for: official, quality: .precise, fullJSON: false, enabledQuality: .precise) == nil)
        #expect(WhisperCLITranscriber.dtwPreset(for: specialized, quality: .precise, fullJSON: true, enabledQuality: .precise) == nil)
        #expect(WhisperCLITranscriber.dtwPreset(for: nil, quality: .precise, fullJSON: true, enabledQuality: .precise) == nil)
        let preset = try #require(WhisperCLITranscriber.dtwPreset(for: official, quality: .precise, fullJSON: true, enabledQuality: .precise))
        #expect(preset == "large.v3.turbo")
        let args = WhisperCLITranscriber.arguments(modelPath: "/fixture/model.bin", audioPath: "/fixture/audio.wav",
            language: "en", outputBase: "/fixture/out", useGPU: true, vadModelPath: nil, fullJSON: true, quality: .precise, dtwPreset: preset)
        #expect(Array(args.suffix(3)) == ["--dtw", "large.v3.turbo", "--no-flash-attn"])
        #expect(WhisperCLITranscriber.dtwIsEnabled(in: "whisper_init_with_params_no_state: dtw        = 1"))
        #expect(!WhisperCLITranscriber.dtwIsEnabled(in: "whisper_init_with_params_no_state: dtw        = 0"))
        #expect(!WhisperCLITranscriber.dtwIsEnabled(in: "unrelated dtw = 1"))
    }

    @Test func vadDiagnosticsDistinguishRequestedFromEffectiveAndHandleConfirmedSilence() {
        let enabled = "whisper_vad: VAD is enabled, processing speech segments only"
        let oneRegion = "whisper_vad: vad_segment_info: orig_start: 10.00, orig_end: 12.50, vad_start: 0.00, vad_end: 2.50"
        let requested = WhisperCLITranscriber.vadStatus(in: enabled)
        #expect(!requested.ran && requested.count == nil && requested.regions == nil)
        let working = WhisperCLITranscriber.vadStatus(in: [enabled, "whisper_vad: detected 1 speech segments", oneRegion].joined(separator: "\n"))
        #expect(working.ran && working.count == 1 && working.regions == [10...12.5])
        let incomplete = WhisperCLITranscriber.vadStatus(in: [enabled, "whisper_vad: detected 2 speech segments", oneRegion].joined(separator: "\n"))
        #expect(incomplete.ran && incomplete.count == 2 && incomplete.regions == nil)
        let silence = WhisperCLITranscriber.vadStatus(in: enabled + "\nwhisper_vad_segments_from_probs: Final speech segments after filtering: 0")
        #expect(silence.ran && silence.count == 0 && silence.regions == [])
    }

    @Test func unrelatedFailuresAfterVadStartupDoNotRestartRecognition() {
        let startup = "whisper_vad: VAD is enabled, processing speech segments only\nggml_metal_init: out of memory"
        let flagError = "error: unknown argument: --suppress-nst\nusage: whisper-cli [options] file0.wav"
        #expect(WhisperCLITranscriber.vadRejection(status: 1, standardError: Data(startup.utf8), outputExists: false) == nil)
        #expect(WhisperCLITranscriber.vadRejection(status: 0, standardError: Data(flagError.utf8), outputExists: false) == nil)
    }
}

@MainActor
@Suite struct TranscriptTimingCacheTests {
    @Test func oldTimingManifestsStillOpenAndNewRunsGetADifferentExactKey() async throws {
        let files = TranscriptionScratchFiles()
        try files.prepare()
        let cacheFolder = files.folder.appendingPathComponent("cache", isDirectory: true)
        let oldFile = files.folder.appendingPathComponent("old.srt")
        let oldText = "1\n00:00:00,000 --> 00:00:30,000\nFixture\n"
        try oldText.write(to: oldFile, atomically: true, encoding: .utf8)
        let identity = TranscriptIdentity(digest: transcriptDigest(Data("fixture".utf8)))
        let options = TranscriptionPipelineOptions(spokenLanguage: "en")
        let model = files.folder.appendingPathComponent("model.bin")
        let old = TranscriptVariant(engine: .whisper, model: model, options: options, timingVersion: nil)
        let current = TranscriptVariant(engine: .whisper, model: model, options: options)
        let oldDigest = transcriptDigest(Data(model.lastPathComponent.utf8))
        #expect(old.key == transcriptDigest(parts: ["whisper", oldDigest, "en", "", "", ""]))
        #expect(old.key != current.key)
        #expect(current.key != TranscriptVariant(engine: .whisper,
            model: files.folder.appendingPathComponent("other/model.bin"), options: options).key)

        let cache = FlayerTranscriptCache(directory: cacheFolder)
        _ = try cache.publish(identity: identity, variant: old, transcript: oldFile, translation: nil,
                              lineCount: 1, detectedLanguage: "en", translatedLineCount: nil,
                              generation: cache.generation, now: Date(timeIntervalSince1970: 1))
        let reopened = FlayerTranscriptCache(directory: cacheFolder)
        let legacy = try #require(await reopened.lookup(identity))
        #expect(legacy.manifest.variant.timingVersion == nil)
        #expect(try String(contentsOf: legacy.transcript, encoding: .utf8) == oldText)
        #expect(await reopened.lookup(identity, variant: current) == nil)
    }
}
