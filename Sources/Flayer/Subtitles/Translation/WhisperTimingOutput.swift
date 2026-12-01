import Foundation

/// The token offsets in whisper-cli's full JSON supplement its SRT output. A cue keeps its
/// SRT text and segment times if the corresponding JSON text or timing cannot be matched.
enum WhisperTimingOutput {
    private struct Offset: Decodable, Hashable {
        let from: Int
        let to: Int

        init(from: Int, to: Int) {
            self.from = from
            self.to = to
        }

        var interval: ClosedRange<Double>? {
            guard from >= 0, to > from else { return nil }
            return Double(from) / 1000...Double(to) / 1000
        }
    }

    private struct Token: Decodable {
        let text: String
        let id: Int
        let offsets: Offset?
        let p: Double?
        let t_dtw: Double?
    }

    private struct Document: Decodable {
        struct Model: Decodable { let multilingual: Bool }
        struct Segment: Decodable {
            let text: String
            let offsets: Offset
            let tokens: [Token]?
        }

        let model: Model?
        let transcription: [Segment]
    }

    private struct SegmentKey: Hashable {
        let offsets: Offset
        let text: String
    }

    private struct TimedText {
        var text: String
        var time: ClosedRange<Double>?
    }

    struct SpeechRegion: Equatable, Sendable {
        let original: ClosedRange<Double>
        let compressed: ClosedRange<Double>
    }

    static func segments(_ cues: [SubtitleCue], json: Data, vadDiagnostics: String? = nil, useDTW: Bool = false) -> [TranscriptionTiming.Segment] {
        let fallback = cues.map { TranscriptionTiming.Segment(cue: $0) }
        guard let document = try? JSONDecoder().decode(Document.self, from: json) else { return fallback }
        let regions = vadDiagnostics.map(speechRegions(in:)) ?? []
        // whisper.cpp's text tokens precede its end-of-text marker. The multilingual vocabulary adds one id.
        let endOfText = document.model?.multilingual == true ? 50_257 : 50_256
        var indexed: [SegmentKey: [Token]] = [:]
        for segment in document.transcription {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = SegmentKey(offsets: segment.offsets, text: text)
            indexed[key] = segment.tokens
        }
        return cues.map { cue in
            guard let start = Int(exactly: (cue.start * 1000).rounded()),
                  let end = Int(exactly: (cue.end * 1000).rounded()),
                  let tokens = indexed[SegmentKey(offsets: Offset(from: start, to: end), text: cue.rawText)] else {
                return TranscriptionTiming.Segment(cue: cue)
            }
            let textTokens = tokens.prefix { $0.id != endOfText }.filter { $0.id < endOfText && !$0.text.isEmpty }
            let probabilities = textTokens.filter { !$0.text.allSatisfy(\.isWhitespace) }.map(\.p)
            let values = probabilities.compactMap { $0 }.filter { (0...1).contains($0) }
            // Partial or invalid probabilities cannot certify a low-confidence cue.
            let probability = values.isEmpty || values.count != probabilities.count ? nil : values.reduce(0, +) / Double(values.count)
            guard vadDiagnostics == nil || !regions.isEmpty else {
                return .init(cue: cue, tokenProbability: probability)
            }
            let heuristic = { words(from: textTokens, spans: textTokens.map { $0.offsets?.interval }, regions: regions) }
            var timedWords: [TranscriptionTiming.Word] = []
            if useDTW, let spans = dtwSpans(for: textTokens, following: tokens.first { $0.id == endOfText }?.t_dtw,
                                            cue: cue, regions: regions) {
                timedWords = words(from: textTokens, spans: spans, regions: regions, cappedAt: cue.end)
            }
            if timedWords.isEmpty { timedWords = heuristic() }
            return .init(cue: cue, words: timedWords, tokenProbability: probability)
        }
    }

    private static func dtwSpans(for tokens: [Token], following: Double?, cue: SubtitleCue,
                                 regions: [SpeechRegion]) -> [ClosedRange<Double>?]? {
        let starts = tokens.compactMap(\.t_dtw)
        guard starts.count == tokens.count, let first = starts.first, let last = starts.last, first >= 0, last.isFinite,
              zip(starts, starts.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        // t_dtw is the start, in centiseconds on the same timeline as heuristic token offsets.
        let boundary = regions.isEmpty ? cue.end : compressedTime(cue.end, in: regions)
        let end = following.flatMap { $0 > last ? $0 / 100 : nil } ?? boundary
        let times = starts.map { $0 / 100 } + [min(end, boundary)]
        guard times[times.count - 1] > last / 100 else { return nil }
        let spans = zip(times, times.dropFirst()).map { $0...$1 }
        if !regions.isEmpty, spans.contains(where: {
            originalTime($0.lowerBound, in: regions).time >= originalTime($0.upperBound, in: regions).time
        }) { return nil }
        return spans.map(Optional.some)
    }

    private static func words(from tokens: [Token], spans: [ClosedRange<Double>?],
                              regions: [SpeechRegion], cappedAt cap: Double? = nil) -> [TranscriptionTiming.Word] {
        var groups: [TimedText] = []
        for (token, span) in zip(tokens, spans) {
            if let end = groups.last?.text.last, let head = token.text.first, !isBoundary(between: end, and: head) {
                let last = groups.count - 1
                groups[last].text += token.text
                if let span, let previous = groups[last].time {
                    guard span.lowerBound >= previous.lowerBound, span.upperBound >= previous.upperBound else { return [] }
                    groups[last].time = previous.lowerBound...span.upperBound
                } else if let span {
                    groups[last].time = span
                }
            } else {
                groups.append(TimedText(text: token.text, time: span))
            }
        }
        var words: [TranscriptionTiming.Word] = []
        for group in groups {
            if group.text.allSatisfy(\.isWhitespace) {
                // Trailing whitespace is irrelevant to the rendered line.
                continue
            }
            guard let interval = group.time else { return [] }
            if regions.isEmpty {
                let end = min(interval.upperBound, cap ?? interval.upperBound)
                guard end > interval.lowerBound else { return [] }
                words.append(.init(text: group.text, start: interval.lowerBound, end: end))
            } else {
                let start = originalTime(interval.lowerBound, in: regions)
                let end = originalTime(interval.upperBound, in: regions)
                let cappedEnd = min(end.time, cap ?? end.time)
                guard cappedEnd > start.time else { return [] }
                words.append(.init(text: group.text, start: start.time, end: cappedEnd, speechRegionStart: start.regionStart))
            }
        }
        return words
    }

    private static func compressedTime(_ original: Double, in regions: [SpeechRegion]) -> Double {
        guard let region = regions.last(where: { $0.original.lowerBound <= original }) else { return 0 }
        let elapsed = min(original, region.original.upperBound) - region.original.lowerBound
        let fraction = elapsed / (region.original.upperBound - region.original.lowerBound)
        return region.compressed.lowerBound + fraction * (region.compressed.upperBound - region.compressed.lowerBound)
    }

    private static func isBoundary(between end: Character, and head: Character) -> Bool {
        if end.isWhitespace { return false } // Keep any leading blank with its next word.
        if head.isWhitespace { return true }
        if opensPunctuation(end) { return false }
        // Never split Latin subwords; CJK has a boundary between timed characters or tokens.
        return (!head.isPunctuation || opensPunctuation(head))
            && (TranscriptionTiming.isFullWidth(end) || TranscriptionTiming.isFullWidth(head))
    }

    private static func opensPunctuation(_ character: Character) -> Bool {
        let category = character.unicodeScalars.first?.properties.generalCategory
        return category == .openPunctuation || category == .initialPunctuation
    }

    /// v1.9.5 writes raw token times on the compressed VAD timeline, while its SRT and
    /// JSON segment times already use the original timeline. The four named diagnostics
    /// are generated from the exact regions used to concatenate audio for recognition.
    static func speechRegions(in diagnostics: String) -> [SpeechRegion] {
        let prefix = "whisper_vad: vad_segment_info: "
        let labels = ["orig_start:", "orig_end:", "vad_start:", "vad_end:"]
        var regions: [SpeechRegion] = []
        for line in diagnostics.split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let fields = line.dropFirst(prefix.count).split { $0.isWhitespace || $0 == "," }
            guard fields.count == 8, labels.indices.allSatisfy({ fields[$0 * 2] == labels[$0] }),
                  let start = Double(fields[1]), let end = Double(fields[3]),
                  let compressedStart = Double(fields[5]), let compressedEnd = Double(fields[7]),
                  end.isFinite, compressedEnd.isFinite,
                  start >= (regions.last?.original.upperBound ?? 0), end > start,
                  compressedStart >= (regions.last?.compressed.upperBound ?? 0), compressedEnd > compressedStart else { return [] }
            regions.append(SpeechRegion(original: start...end, compressed: compressedStart...compressedEnd))
        }
        return regions
    }

    private static func originalTime(_ compressed: Double, in regions: [SpeechRegion]) -> (time: Double, regionStart: Double) {
        var lower = 0
        var upper = regions.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if regions[middle].compressed.lowerBound <= compressed { lower = middle + 1 } else { upper = middle }
        }
        let index = max(0, lower - 1)
        let region = regions[index]
        if compressed > region.compressed.upperBound, lower < regions.count {
            let next = regions[lower]
            if next.compressed.lowerBound - compressed < compressed - region.compressed.upperBound {
                return (next.original.lowerBound, next.original.lowerBound)
            }
        }
        let elapsed = max(0, min(compressed, region.compressed.upperBound) - region.compressed.lowerBound)
        let fraction = elapsed / (region.compressed.upperBound - region.compressed.lowerBound)
        let time = region.original.lowerBound + fraction * (region.original.upperBound - region.original.lowerBound)
        return (time, region.original.lowerBound)
    }
}
