import Foundation

/// Timing policy for freshly recognized text. Cached subtitle files bypass this stage.
enum TranscriptionTiming {
    struct Rules: Sendable {
        /// Allow a final word to stay visible for a quarter second.
        var tail = 0.25
        var minimumGap = 0.08
        /// A cue that the next cue's start would leave shorter than this is merged into that cue instead of being clipped.
        var minimumVisibleTime = 0.05
        var vadLead = 0.10
        /// Reading padding has a one-second floor and a seven-second ceiling.
        var minimumReadingTime = 1.0
        var maximumCueTime = 7.0
        var cjkCueTime = 5.0
        var latinCharactersPerSecond = 17.0
        var cjkCharactersPerSecond = 9.0
        /// Two lines of 42 Latin columns. CJK lines target 20 full-width characters.
        var maximumColumns = 84
        var cjkLineColumns = 40
        /// Prefer sentence punctuation in the second half of a line that must split.
        var preferredBreakFraction = 0.5
        var fragmentDuration = 0.30
        var fragmentGap = 0.15
    }

    struct Word: Sendable {
        /// Includes any whitespace that precedes this word in the recognized text.
        let text: String
        let start: Double
        let end: Double
        var speechRegionStart: Double? = nil
    }

    struct Segment: Sendable {
        var cue: SubtitleCue
        var words: [Word] = []
        var tokenProbability: Double? = nil
    }

    struct Result {
        let cues: [SubtitleCue]
        let coarseTimingCues: Int
        let removedCues: Int
    }

    private struct Candidate {
        var cue: SubtitleCue
        var speechEnd: Double
        var coarseEnd: Double? = nil
    }

    static func refine(_ cues: [SubtitleCue], rules: Rules = .init()) -> [SubtitleCue] {
        refine(cues.map { Segment(cue: $0) }, rules: rules)
    }

    static func refine(_ segments: [Segment], rules: Rules = .init()) -> [SubtitleCue] {
        process(segments, rules: rules).cues
    }

    /// Progressively clean source cues before splitting, so layout cannot manufacture repeats.
    static func process(_ segments: [Segment], quality: TranscriptionQuality = .fast, language: String = "auto",
                        speechRegions: [ClosedRange<Double>]? = nil, rules: Rules = .init()) -> Result {
        let kept = quality == .fast ? segments : filter(segments, language: language, speechRegions: speechRegions)
        let ordered = kept.flatMap { candidates(for: $0, rules: rules) }.enumerated()
            .sorted { ($0.element.cue.start, $0.offset) < ($1.element.cue.start, $1.offset) }.map(\.element)
        var merged: [Candidate] = []
        for candidate in ordered {
            if let previous = merged.last, let combined = merge(previous, candidate, rules: rules) {
                merged[merged.count - 1] = combined
            } else if let previous = merged.last,
                      overlapsSubstantially(previous, candidate, rules: rules)
                        || candidate.cue.start - rules.minimumGap - previous.cue.start < rules.minimumVisibleTime {
                // Keep both texts if clipping would cut a large part of speech timed only by the segment, or leave an
                // empty cue. Small overlaps are clipped below, so a run of slightly overlapping cues stays separate.
                merged[merged.count - 1] = join(previous, candidate, rules: rules)
            } else {
                merged.append(candidate)
            }
        }
        let firstID = segments.first?.cue.id ?? 0
        let cues = merged.enumerated().map { index, candidate in
            var cue = candidate.cue
            if index + 1 < merged.count {
                cue.end = max(cue.start, min(cue.end, merged[index + 1].cue.start - rules.minimumGap))
            }
            if cue.text.contains(where: isFullWidth), let wrapped = cjkLayout(cue.text, rules: rules), wrapped != cue.text {
                cue.text = wrapped
                cue.rawText = wrapped
            }
            cue.id = firstID + index
            return cue
        }
        let coarseCount = merged.reduce(0) { $0 + ($1.coarseEnd == nil ? 0 : 1) }
        return Result(cues: cues, coarseTimingCues: coarseCount,
                      removedCues: segments.count - kept.count)
    }

    private static let silencePhrases: [String: Set<String>] = [
        "ja": ["ご視聴ありがとうございました"], // l10n-ignore: Stock phrase observed in Whisper output on silence.
        "en": ["thank you for watching", "subtitles by the amara.org community"], // Stock phrases observed in Whisper output on silence.
        "zh": ["请不吝点赞 订阅 转发 打赏支持明镜与点点栏目"], // l10n-ignore: Stock phrase observed in Whisper output on silence.
        "ko": ["시청해주셔서 감사합니다"], // l10n-ignore: Stock phrase observed in Whisper output on silence.
    ]

    private static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func filter(_ segments: [Segment], language: String, speechRegions: [ClosedRange<Double>]?) -> [Segment] {
        let phrases = silencePhrases[language] ?? []
        var last = ""
        var consecutive = 0
        return segments.filter { segment in
            let text = normalized(segment.cue.text)
            consecutive = text == last ? consecutive + 1 : 1
            last = text
            let phrase = text.trimmingCharacters(in: CharacterSet(charactersIn: ".!?。！？")) // l10n-ignore: Match transcript punctuation.
            guard consecutive > 2 || phrases.contains(phrase) else { return true }
            // Missing probabilities or missing VAD mapping are not evidence. A confirmed
            // count of zero speech regions is passed as a known empty list, rather than nil.
            let lowConfidence = segment.tokenProbability.map { $0 < 0.35 } ?? false
            let outsideSpeech = speechRegions.map { regions in
                !regions.contains { $0.lowerBound <= segment.cue.end && $0.upperBound >= segment.cue.start }
            } ?? false
            return !lowConfidence && !outsideSpeech
        }
    }

    private static func candidates(for segment: Segment, rules: Rules) -> [Candidate] {
        // Invalid word times must not drop text or reorder the spoken sentence.
        let words = segment.words
        let cue = segment.cue
        guard !words.isEmpty,
              words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) == cue.text,
              words.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }),
              zip(words, words.dropFirst()).allSatisfy({ first, second in first.start <= second.start && first.end <= second.end }) else {
            return coarseCandidates(for: cue, rules: rules)
        }

        let cjk = cue.text.contains(where: isFullWidth)
        let maximumTime = cjk ? rules.cjkCueTime : rules.maximumCueTime
        let widths = words.map { columns($0.text) }
        var result: [Candidate] = []
        var lower = 0
        while lower < words.count {
            var upper = lower + 1
            var width = widths[lower]
            var sentenceEnd: Int?
            while upper < words.count {
                if endsSentence(words[upper - 1].text) || cjk && words[upper].text.first?.isWhitespace == true { sentenceEnd = upper }
                let tooLong = words[upper].end - words[lower].start + rules.tail > maximumTime
                let tooWide = cjk ? cjkLayout(words[lower...upper].map(\.text).joined(), rules: rules) == nil
                    : width + widths[upper] > rules.maximumColumns
                if tooLong || tooWide {
                    // Prefer a nearby sentence boundary, while leaving short lines with their following words.
                    if let sentenceEnd, Double(sentenceEnd - lower) >= Double(upper - lower) * rules.preferredBreakFraction {
                        upper = sentenceEnd
                    }
                    break
                }
                width += widths[upper]
                upper += 1
            }
            let first = words[lower]
            let last = words[upper - 1]
            var refined = cue
            refined.start = max(first.start, (first.speechRegionStart ?? first.start) - rules.vadLead)
            refined.start = min(last.end, refined.start)
            refined.end = last.end + rules.tail
            if upper - lower != words.count {
                refined.text = words[lower..<upper].map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                refined.rawText = refined.text
            }
            result.append(Candidate(cue: refined, speechEnd: last.end))
            lower = upper
        }
        return result
    }

    private static func coarseCandidates(for cue: SubtitleCue, rules: Rules) -> [Candidate] {
        let cjk = cue.text.contains(where: isFullWidth)
        var padded = cue
        padded.end = max(cue.end, cue.start + minimumReadingTime(cue.text, rules: rules))
        guard cjk else { return [Candidate(cue: padded, speechEnd: cue.end, coarseEnd: cue.end)] }

        // Only coarse times are known. Split the text into readable chunks and distribute them
        // proportionally, keeping the final chunk visible through the original segment end.
        let text = Array(inlineText(cue.text))
        let timeRatio = rules.cjkCueTime / max(padded.duration, rules.cjkCueTime)
        let capacity = max(1, min(rules.cjkLineColumns * 2, Int((Double(columns(String(text))) * timeRatio).rounded(.down))))
        var chunks: [String] = []
        var lower = 0
        while lower < text.count {
            var upper = preferredBreak(in: text, from: lower, columns: capacity, rules: rules)
            while upper > lower + 1 && cjkLayout(String(text[lower..<upper]), rules: rules) == nil {
                upper = preferredBreak(in: text, from: lower, columns: columns(String(text[lower..<upper])) - 1, rules: rules)
            }
            let chunk = String(text[lower..<upper]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { chunks.append(chunk) }
            lower = upper
        }
        guard chunks.count > 1 else { return [Candidate(cue: padded, speechEnd: cue.end, coarseEnd: cue.end)] }
        let weights = chunks.map(columns)
        let total = Double(weights.reduce(0, +))
        var consumed = 0
        return chunks.enumerated().map { index, chunk in
            var part = cue
            part.start = cue.start + padded.duration * Double(consumed) / total
            consumed += weights[index]
            part.end = index + 1 == chunks.count ? padded.end : cue.start + padded.duration * Double(consumed) / total
            part.text = chunk
            part.rawText = chunk
            let speechEnd = min(part.end, cue.end)
            return Candidate(cue: part, speechEnd: speechEnd, coarseEnd: speechEnd)
        }
    }

    private static func merge(_ left: Candidate, _ right: Candidate, rules: Rules) -> Candidate? {
        let leftDuration = left.speechEnd - left.cue.start
        let rightDuration = right.speechEnd - right.cue.start
        guard min(leftDuration, rightDuration) < rules.fragmentDuration,
              leftDuration > 0, rightDuration > 0,
              abs(right.cue.start - left.speechEnd) <= rules.fragmentGap,
              fitsTogether(left, right, rules: rules) else { return nil }
        return join(left, right, rules: rules)
    }

    /// Whether the joined cue stays within the cue-time cap and the layout of one cue.
    private static func fitsTogether(_ left: Candidate, _ right: Candidate, rules: Rules) -> Bool {
        let cjk = left.cue.text.contains(where: isFullWidth) || right.cue.text.contains(where: isFullWidth)
        guard max(left.cue.end, right.cue.end) - left.cue.start <= (cjk ? rules.cjkCueTime : rules.maximumCueTime),
              let last = left.cue.text.last, let first = right.cue.text.first else { return false }
        let combined = joinedText(left.cue.text, last: last, right.cue.text, first: first)
        return cjk ? cjkLayout(combined, rules: rules) != nil : columns(combined) <= rules.maximumColumns
    }

    /// A coarse-timed cue whose speech end lies well inside the next cue is joined to it, as clipping would cut
    /// a large part of the words. The overlap must exceed half of the shorter cue's speech and the result must
    /// still fit one cue. Smaller overlaps are clipped instead.
    private static func overlapsSubstantially(_ left: Candidate, _ right: Candidate, rules: Rules) -> Bool {
        guard let coarseEnd = left.coarseEnd, right.cue.start < coarseEnd else { return false }
        let shorter = min(coarseEnd - left.cue.start, right.speechEnd - right.cue.start)
        return coarseEnd - right.cue.start > 0.5 * shorter && fitsTogether(left, right, rules: rules)
    }

    private static func joinedText(_ left: String, last: Character, _ right: String, first: Character) -> String {
        left + (isFullWidth(last) && isFullWidth(first) ? "" : " ") + right
    }

    /// Joins two candidates without any size limit, so that no text is lost.
    private static func join(_ left: Candidate, _ right: Candidate, rules: Rules) -> Candidate {
        var merged = left
        if let last = left.cue.text.last, let first = right.cue.text.first {
            merged.cue.text = joinedText(left.cue.text, last: last, right.cue.text, first: first)
        } else {
            merged.cue.text = left.cue.text + right.cue.text
        }
        merged.cue.rawText = merged.cue.text
        merged.cue.end = max(left.cue.end, right.cue.end)
        merged.speechEnd = max(left.speechEnd, right.speechEnd)
        merged.coarseEnd = [left.coarseEnd, right.coarseEnd].compactMap { $0 }.max()
        if let leftEnd = left.coarseEnd, let rightEnd = right.coarseEnd {
            merged.cue.end = max(leftEnd, rightEnd, merged.cue.start + minimumReadingTime(merged.cue.text, rules: rules))
        }
        return merged
    }

    private static func minimumReadingTime(_ text: String, rules: Rules) -> Double {
        let readingTime = text.reduce(0.0) { time, character in
            time + 1 / (isFullWidth(character) ? rules.cjkCharactersPerSecond : rules.latinCharactersPerSecond)
        }
        let maximumTime = text.contains(where: isFullWidth) ? rules.cjkCueTime : rules.maximumCueTime
        return min(maximumTime, max(rules.minimumReadingTime, readingTime + rules.tail))
    }

    static func isFullWidth(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        switch scalar {
        case 0x1100...0x11ff, 0x2e80...0x9fff, 0xac00...0xd7ff, 0xf900...0xfaff,
             0xff01...0xff60, 0xffe0...0xffe6, 0x20000...0x323af: return true
        default: return false
        }
    }

    private static func columns(_ text: String) -> Int {
        text.reduce(0) { $0 + (isFullWidth($1) ? 2 : 1) }
    }

    private static func inlineText(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map(String.init).joined(separator: " ")
    }

    private static func cjkLayout(_ text: String, rules: Rules) -> String? {
        let text = inlineText(text).trimmingCharacters(in: .whitespaces)
        guard columns(text) > rules.cjkLineColumns else { return text }
        guard columns(text) <= rules.cjkLineColumns * 2 else { return nil }
        let characters = Array(text)
        let minimum = columns(text) - rules.cjkLineColumns
        let preferred = preferredBreak(in: characters, from: 0, columns: rules.cjkLineColumns, minimum: minimum, rules: rules)
        let left = String(characters[..<preferred]).trimmingCharacters(in: .whitespaces)
        let right = String(characters[preferred...]).trimmingCharacters(in: .whitespaces)
        guard columns(right) <= rules.cjkLineColumns else { return nil }
        return left + "\n" + right
    }

    private static func preferredBreak(in text: [Character], from start: Int, columns limit: Int, minimum: Int = 0, rules: Rules) -> Int {
        var upper = start
        var width = 0
        var safe: Int?
        var preferred: Int?
        while upper < text.count {
            let nextWidth = width + (isFullWidth(text[upper]) ? 2 : 1)
            if nextWidth > limit { break }
            width = nextWidth
            upper += 1
            guard upper < text.count else { return upper }
            guard width >= minimum else { continue }
            let last = text[upper - 1]
            let next = text[upper]
            if !next.isPunctuation && (isFullWidth(last) || isFullWidth(next) || last.isWhitespace || next.isWhitespace) {
                safe = upper
            }
            if endsSentence(String(last)) || last.isWhitespace || next.isWhitespace {
                if Double(width) >= Double(limit) * rules.preferredBreakFraction { preferred = upper }
            }
        }
        return preferred ?? safe ?? max(start + 1, upper)
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let scalar = text.last(where: { !$0.isWhitespace })?.unicodeScalars.last?.value else { return false }
        switch scalar {
        case 0x21, 0x2e, 0x3f, 0x3001, 0x3002, 0xff01, 0xff1f: return true
        default: return false
        }
    }
}
