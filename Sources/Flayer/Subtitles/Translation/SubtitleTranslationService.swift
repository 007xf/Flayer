import Foundation
import Darwin

/// Providers receive plain visible text, never ASS override tags, HTML or cue timings.
public protocol SubtitleTextTranslating {
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String
}

/// How many cues one batch request may carry: about 20, and fewer when they are long.
public struct SubtitleBatchLimits: Equatable, Sendable {
    public var maximumCues: Int
    public var maximumCharacters: Int
    public init(maximumCues: Int = 20, maximumCharacters: Int = 4000) {
        self.maximumCues = max(1, maximumCues)
        self.maximumCharacters = max(1, maximumCharacters)
    }
}

/// The answer to one batch. `outputs` is aligned with the lines that were sent; nil marks a line the translator could not translate
/// (its batch failed after the retries). `failure` is the error that ended a failed batch.
public struct SubtitleBatchResult: Sendable {
    public let outputs: [String?]
    public let failure: (any Error)?
    public init(outputs: [String?], failure: (any Error)?) { self.outputs = outputs; self.failure = failure }
}

/// An optional second protocol for translators that take several lines at once, with the neighbouring lines as context.
/// `SubtitleTranslationService` uses it when the translator conforms and `batchLimits` is not nil; otherwise it behaves as before.
/// Lines carry plain text only, never a time. A translator throws only for a failure that retrying cannot cure (and for
/// cancellation); a batch that stays failed is reported through `SubtitleBatchResult`.
public protocol SubtitleBatchTranslating: SubtitleTextTranslating {
    var batchLimits: SubtitleBatchLimits? { get }
    var maximumConcurrentBatches: Int { get }
    func translateBatch(_ lines: [String], before: [String], after: [String],
                        sourceLanguage: String, targetLanguage: String) async throws -> SubtitleBatchResult
}

public extension SubtitleBatchTranslating {
    /// Stateful translators remain serial unless they explicitly opt in.
    var maximumConcurrentBatches: Int { 1 }
}

public enum SubtitleTranslationMode: String, Codable, CaseIterable, Sendable {
    case translatedOnly
    case bilingual
}

public enum SubtitleTranslationError: LocalizedError {
    case unsupportedFormat
    case malformedDocument(String)
    case invalidLanguage
    case invalidTranslation
    case fileTooLarge
    case outputExists
    case invalidDestination
    case invalidEndpoint
    case http(Int)
    case invalidResponse
    case responseTooLarge
    case keychain(Int32)
    case appleUnavailable
    case appleModelsNotInstalled
    case sourceLanguageRequired
    case openAI(OpenAICompatibleFailure)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat: return "Style-preserving translation supports SRT, WebVTT, ASS and SSA."
        case .malformedDocument(let reason): return "Subtitle structure is invalid: \(reason)"
        case .invalidLanguage: return "Use a nonempty language identifier such as en, zh-Hans or ja."
        case .invalidTranslation: return "The translation provider returned empty text or unsafe control/formatting characters."
        case .fileTooLarge: return "Subtitle input exceeds the 32 MiB limit."
        case .outputExists: return "The destination already exists. Choose a new subtitle filename."
        case .invalidDestination: return "Subtitle translation requires separate local input and output files."
        case .invalidEndpoint: return "DeepLX requires HTTPS, or HTTP on loopback, without URL credentials, query or fragment."
        case .http(let status): return "DeepLX returned HTTP \(status)."
        case .invalidResponse: return "DeepLX returned an invalid translation response."
        case .responseTooLarge: return "DeepLX response exceeds the size limit."
        case .keychain(let code): return "The translation credential could not be accessed (Keychain \(code))."
        case .appleUnavailable: return "Apple Translation requires macOS 15 with an injected UI session, or macOS 26 with installed languages."
        case .appleModelsNotInstalled: return "Install the source and target languages using Apple's translation UI, then retry."
        case .sourceLanguageRequired: return "Apple's background translation requires an explicit source language."
        case .openAI(let failure): return "The OpenAI-compatible translation service failed: \(failure.diagnostic)."
        }
    }
}

public struct SubtitleTranslationProgress: Sendable {
    public let completedSegments: Int
    public let totalSegments: Int
}

public struct SubtitleTranslationResult: Sendable {
    public let text: String
    public let translatedSegmentCount: Int
    public let skippedCueCount: Int
    public let warnings: [String]
}

/// A lexical editor of subtitle source, intentionally independent of the playback parser.
/// It changes only visible text ranges, preserving the source's styles, fields and EOLs.
public enum SubtitleTranslationService {
    public static let maximumInputBytes = 32 * 1024 * 1024

    public static func translate(
        text: String, format: SubtitleFormat,
        sourceLanguage: String = "auto", targetLanguage: String,
        mode: SubtitleTranslationMode = .bilingual,
        options: SubtitleTranslationOptions = .init(),
        using translator: any SubtitleTextTranslating,
        progress: (@Sendable (SubtitleTranslationProgress) -> Void)? = nil
    ) async throws -> SubtitleTranslationResult {
        guard text.utf8.count <= maximumInputBytes else { throw SubtitleTranslationError.fileTooLarge }
        guard validLanguage(sourceLanguage), validLanguage(targetLanguage), targetLanguage.lowercased() != "auto" else {
            throw SubtitleTranslationError.invalidLanguage
        }
        try Task.checkCancellation()
        let document = try TranslationSourceDocument(text: text, format: format)
        let layoutTags = try options.assLayoutTags()
        let plans = document.payloads.map { payload in TranslationPayloadPlan(payload: payload, source: String(text[payload.range]), format: format) }
        let total = plans.reduce(0) { $0 + $1.visibleCount }
        var completed = 0
        var cache: [String: String] = [:]
        var replacements: [(Range<String.Index>, String)] = []
        var warnings: [String] = []
        var skipped = 0
        var identicalCues = 0
        progress?(.init(completedSegments: 0, totalSegments: total))
        // A translator that takes numbered batches gets the whole text in a first pass; the pass fills `cache`, so that the loop below
        // finds every answer there. Units whose batch failed are in `failedKeys`: their cues keep the original text.
        var failedKeys = Set<String>()
        var failedCues: [Int] = []
        let batcher = (translator as? any SubtitleBatchTranslating).flatMap { $0.batchLimits == nil ? nil : $0 }
        if let batcher {
            failedKeys = try await translateInBatches(plans: plans, wholeCue: options.translateWholeCue, format: format, batcher: batcher,
                                                      sourceLanguage: sourceLanguage, targetLanguage: targetLanguage,
                                                      total: total, cache: &cache, progress: progress)
        }
        for plan in plans {
            try Task.checkCancellation()
            if let warning = plan.skipReason {
                skipped += 1
                warnings.append("Cue \(plan.payload.ordinal): \(warning)")
                continue
            }
            if batcher != nil, plan.batchUnits(wholeCue: options.translateWholeCue).contains(where: { failedKeys.contains($0.key) }) {
                // Nothing is written for this cue: its text and its times stay exactly as they were.
                skipped += 1
                failedCues.append(plan.payload.ordinal)
                continue
            }
            var contextFragments: [String]?
            var addedStyleWarning = false
            if options.translateWholeCue, plan.visibleCount > 1 {
                let visibleRuns: [(String, Int)] = plan.tokens.compactMap { token in
                    if case .visible(let prefix, let text, let suffix) = token {
                        return (prefix + text + suffix, text.count)
                    }
                    return nil
                }
                let plain = plan.wholeCuePlain
                do {
                    let key = "\u{0}whole-cue:" + plain
                    let candidate: String
                    if let hit = cache[key] { candidate = hit }
                    else {
                        candidate = try await translator.translate(plain, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
                        _ = try validated(candidate, format: format)
                        cache[key] = candidate
                    }
                    if mode == .bilingual, identicalText(candidate, plain) {
                        identicalCues += 1
                        completed += plan.visibleCount
                        if batcher == nil { progress?(.init(completedSegments: completed, totalSegments: total)) }
                        continue
                    }
                    contextFragments = proportionalFragments(candidate.trimmingCharacters(in: .whitespacesAndNewlines),
                                                             weights: visibleRuns.map(\.1))
                    if !warnings.contains(FL("跨样式文本按整句翻译，译文按原文字数比例分配到样式段；请复核样式与词语的对应。")) {
                        warnings.append(FL("跨样式文本按整句翻译，译文按原文字数比例分配到样式段；请复核样式与词语的对应。"))
                        addedStyleWarning = true
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    warnings.append(FL("第 \(plan.payload.ordinal) 条整句翻译未成功，已回退到逐样式段翻译。"))
                }
            }
            var translated = ""
            var contextIndex = 0
            for token in plan.tokens {
                switch token {
                case .literal(let value): translated += value
                case .visible(let prefix, let value, let suffix):
                    try Task.checkCancellation()
                    let output: String
                    if let fragments = contextFragments {
                        let fragment = fragments[contextIndex]
                        contextIndex += 1
                        if let first = fragment.firstIndex(where: { !$0.isWhitespace }), let last = fragment.lastIndex(where: { !$0.isWhitespace }) {
                            let inner = try validated(String(fragment[first...last]), format: format)
                            output = String(fragment[..<first]) + inner + String(fragment[fragment.index(after: last)...])
                        } else { output = fragment }
                    } else if let hit = cache[value] { output = hit }
                    else {
                        let candidate = try await translator.translate(value, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
                        try Task.checkCancellation()
                        output = try validated(candidate, format: format)
                        cache[value] = output
                    }
                    translated += prefix + output + suffix
                    completed += 1
                    if batcher == nil { progress?(.init(completedSegments: completed, totalSegments: total)) }
                }
            }
            guard plan.visibleCount > 0 else { continue }
            let original = String(text[plan.payload.range])
            let replacement: String
            if mode == .translatedOnly {
                replacement = (format == .ass || format == .ssa) ? layoutTags + translated : translated
            }
            else if identicalText(original, translated) {
                identicalCues += 1
                // The cue is written unchanged, so the redistribution this cue triggered needs no review.
                if addedStyleWarning { warnings.removeAll { $0 == FL("跨样式文本按整句翻译，译文按原文字数比例分配到样式段；请复核样式与词语的对应。") } }
                continue
            }
            else if format == .ass || format == .ssa {
                // Reset to the event's named base style before replaying its override tags.
                let style = plan.payload.styleName
                let reset = style.contains(where: { "{}\\\r\n".contains($0) }) ? "{\\r}" : "{\\r\(style)}"
                if options.translatedPosition == .below {
                    replacement = original + "\\N" + reset + layoutTags + translated
                } else {
                    replacement = layoutTags + translated + "\\N" + reset + original
                }
            } else {
                replacement = options.translatedPosition == .below
                    ? original + document.preferredEOL + translated
                    : translated + document.preferredEOL + original
                if !layoutTags.isEmpty, !warnings.contains(FL("SRT/WebVTT 不支持 ASS 字号、字体与颜色覆盖；仅应用双语上下顺序。")) {
                    warnings.append(FL("SRT/WebVTT 不支持 ASS 字号、字体与颜色覆盖；仅应用双语上下顺序。"))
                }
            }
            replacements.append((plan.payload.range, replacement))
        }
        if !failedCues.isEmpty {
            warnings.append(FL("有 \(failedCues.count) 句翻译失败，已保留原文：第 \(cueRanges(failedCues)) 句"))
        }
        if identicalCues > 0 {
            warnings.append(FL("有 \(identicalCues) 句的译文与原文相同，未重复写出。"))
        }
        var result = text
        // Source indices remain valid because replacements are applied back to front.
        for (range, replacement) in replacements.reversed() { result.replaceSubrange(range, with: replacement) }
        return .init(text: result, translatedSegmentCount: completed, skippedCueCount: skipped, warnings: warnings)
    }

    private static func identicalText(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines) == rhs.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Batches

    /// The first pass for a batch translator. Every text that needs a translation is sent once, in document order, in batches of
    /// at most `limits.maximumCues` lines and `limits.maximumCharacters` characters, with up to three lines of context before and
    /// after. Answers are validated like single answers and stored in `cache`. The keys that could not be translated are returned.
    private static func translateInBatches(
        plans: [TranslationPayloadPlan], wholeCue: Bool, format: SubtitleFormat, batcher: any SubtitleBatchTranslating,
        sourceLanguage: String, targetLanguage: String, total: Int, cache: inout [String: String],
        progress: (@Sendable (SubtitleTranslationProgress) -> Void)?
    ) async throws -> Set<String> {
        guard let limits = batcher.batchLimits else { return [] }
        let ordered = plans.filter { $0.skipReason == nil }.flatMap { $0.batchUnits(wholeCue: wholeCue) }
        var seen = Set<String>()
        var pending: [(index: Int, unit: TranslationBatchUnit)] = []
        for (index, unit) in ordered.enumerated() where seen.insert(unit.key).inserted { pending.append((index, unit)) }
        var failed = Set<String>()
        var done = 0
        var failedInARow = 0, succeeded = 0
        typealias Work = (range: Range<Int>, lines: [String], before: [String], after: [String])
        var cursor = 0, batchesCompleted = 0
        func nextBatch() -> Work? {
            guard cursor < pending.count else { return nil }
            let start = cursor
            var characters = 0
            while cursor < pending.count, cursor - start < limits.maximumCues {
                let size = pending[cursor].unit.text.count
                if cursor > start, characters + size > limits.maximumCharacters { break }
                characters += size; cursor += 1
            }
            let items = pending[start..<cursor], first = items.first!.index, last = items.last!.index
            return (start..<cursor, items.map(\.unit.text), ordered[max(0, first - 3)..<first].map(\.text),
                    ordered[min(ordered.count, last + 1)..<min(ordered.count, last + 4)].map(\.text))
        }
        let capacity = min(4, max(1, batcher.maximumConcurrentBatches))
        while cursor < pending.count {
            try Task.checkCancellation()
            // Start serially: invalid credentials or three unusable first responses must not
            // amplify requests. Only established providers may overlap later independent batches.
            let width = succeeded > 0 && batchesCompleted >= 3 ? capacity : 1
            let block = (0..<width).compactMap { _ in nextBatch() }
            func fetch(_ w: Work) async throws -> SubtitleBatchResult {
                try Task.checkCancellation()
                return try await batcher.translateBatch(w.lines, before: w.before, after: w.after,
                                                        sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
            }
            let answers: [SubtitleBatchResult]
            if block.count == 1 {
                answers = [try await fetch(block[0])]
            } else {
                answers = try await withThrowingTaskGroup(of: (Int, SubtitleBatchResult).self) { group in
                    for (n, w) in block.enumerated() { group.addTask { (n, try await fetch(w)) } }
                    var collected = Array<SubtitleBatchResult?>(repeating: nil, count: block.count)
                    for try await (n, answer) in group { collected[n] = answer }
                    return collected.compactMap { $0 }
                }
            }
            for (w, answer) in zip(block, answers) {
                try Task.checkCancellation()
                var accepted = 0
                for (offset, item) in pending[w.range].enumerated() {
                    let candidate = offset < answer.outputs.count ? answer.outputs[offset] : nil
                    guard let candidate, let checked = try? validated(candidate, format: format) else { failed.insert(item.unit.key); continue }
                    cache[item.unit.key] = item.unit.isWholeCue ? candidate : checked
                    accepted += 1
                }
                if accepted == 0 {
                    failedInARow += 1
                    if succeeded == 0, failedInARow >= 3 { throw answer.failure ?? SubtitleTranslationError.invalidResponse }
                } else { failedInARow = 0; succeeded += 1 }
                done += w.range.count; batchesCompleted += 1
                if total > 0 {
                    progress?(.init(completedSegments: min(total, Int(Double(total) * Double(done) / Double(max(pending.count, 1)))), totalSegments: total))
                }
            }
        }
        return failed
    }

    /// Whether `warning` is the message of cues whose translation failed (any numbers, any interface language).
    public static func isFailedCuesWarning(_ warning: String) -> Bool {
        let one = "\u{1}", two = "\u{2}"
        let sample = FL("有 \(one) 句翻译失败，已保留原文：第 \(two) 句")
        guard let a = sample.firstIndex(of: "\u{1}"), let b = sample.firstIndex(of: "\u{2}") else { return false }
        let (low, high) = a < b ? (a, b) : (b, a)
        let head = String(sample[..<low]), middle = String(sample[sample.index(after: low)..<high]), tail = String(sample[sample.index(after: high)...])
        return warning.hasPrefix(head) && warning.hasSuffix(tail) && warning.contains(middle) && warning.count > head.count + tail.count
    }

    /// Cue numbers as ranges: 41–60、83.
    static func cueRanges(_ ordinals: [Int]) -> String {
        let sorted = Array(Set(ordinals)).sorted()
        var parts: [String] = []
        var index = 0
        while index < sorted.count {
            var end = index
            while end + 1 < sorted.count, sorted[end + 1] == sorted[end] + 1 { end += 1 }
            parts.append(end > index ? "\(sorted[index])–\(sorted[end])" : "\(sorted[index])")
            index = end + 1
        }
        let shown = parts.prefix(20).joined(separator: FL("、"))
        return parts.count > 20 ? shown + "…" : shown
    }

    /// Writes UTF-8 atomically to a new filename. The source and existing outputs are never overwritten.
    @discardableResult
    public static func translateFile(
        source: URL, destination: URL,
        sourceLanguage: String = "auto", targetLanguage: String,
        mode: SubtitleTranslationMode = .bilingual,
        options: SubtitleTranslationOptions = .init(),
        using translator: any SubtitleTextTranslating,
        progress: (@Sendable (SubtitleTranslationProgress) -> Void)? = nil
    ) async throws -> SubtitleTranslationResult {
        guard source.isFileURL, destination.isFileURL,
              source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else {
            throw SubtitleTranslationError.invalidDestination
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw SubtitleTranslationError.outputExists }
        let size = (try source.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard size <= maximumInputBytes else { throw SubtitleTranslationError.fileTooLarge }
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard data.count <= maximumInputBytes else { throw SubtitleTranslationError.fileTooLarge }
        guard let format = SubtitleFormat(fileExtension: source.pathExtension), [.srt, .ass, .ssa, .webVTT].contains(format) else {
            throw SubtitleTranslationError.unsupportedFormat
        }
        // The legacy decoder normalizes EOLs, so handle Unicode encodings directly first.
        let text: String
        if (data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) || data.starts(with: [0x00, 0x00, 0xFE, 0xFF])), let decoded = String(data: data, encoding: .utf32) { text = decoded }
        else if (data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])), let decoded = String(data: data, encoding: .utf16) { text = decoded }
        else if let decoded = String(data: data, encoding: .utf8) { text = decoded }
        else {
            let detected = SubtitleTextDecoder.decode(data: data)
            guard !detected.usedLossyConversion, let decoded = String(data: data, encoding: detected.encoding) else {
                throw SubtitleTranslationError.malformedDocument("subtitle encoding cannot be decoded without data loss")
            }
            text = decoded
        }
        let result = try await translate(text: text, format: format, sourceLanguage: sourceLanguage,
                                         targetLanguage: targetLanguage, mode: mode, options: options, using: translator, progress: progress)
        try Task.checkCancellation()
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".flayer-translation-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data(result.text.utf8).write(to: temporary, options: [.atomic, .completeFileProtectionUnlessOpen])
        try Task.checkCancellation()
        // link(2) is atomic and fails with EEXIST; a late-created output cannot be overwritten.
        let status = temporary.withUnsafeFileSystemRepresentation { tempPath in
            destination.withUnsafeFileSystemRepresentation { outputPath in
                Darwin.link(tempPath!, outputPath!)
            }
        }
        if status != 0 {
            if errno == EEXIST { throw SubtitleTranslationError.outputExists }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return result
    }

    /// Split on Character boundaries and prefer nearby word boundaries for spaced
    /// languages. Formatting tokens never leave their original positions.
    private static func proportionalFragments(_ text: String, weights: [Int]) -> [String] {
        guard !weights.isEmpty else { return [] }
        let characters = Array(text)
        let total = max(1, weights.reduce(0, +))
        let hasSpaces = characters.contains(where: \.isWhitespace)
        var previous = 0, accumulated = 0
        var result: [String] = []
        for (index, weight) in weights.enumerated() {
            accumulated += weight
            var end = index == weights.count - 1 ? characters.count : Int((Double(characters.count) * Double(accumulated) / Double(total)).rounded())
            end = max(previous, min(characters.count, end))
            if end < characters.count, end > previous, hasSpaces {
                let low = max(previous, end - 5), high = min(characters.count - 1, end + 5)
                if low <= high, let boundary = (low...high).filter({ characters[$0].isWhitespace }).min(by: { abs($0 - end) < abs($1 - end) }) {
                    end = max(previous, boundary + 1)
                }
            }
            result.append(String(characters[previous..<end]))
            previous = end
        }
        return result
    }

    private static func validLanguage(_ value: String) -> Bool {
        value.count <= 32 && value.range(of: #"^[A-Za-z]{2,8}(?:[-_][A-Za-z0-9]{1,8})*$"#, options: .regularExpression) != nil
    }

    private static func validated(_ candidate: String, format: SubtitleFormat) throws -> String {
        let text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 64 * 1024,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SubtitleTranslationError.invalidTranslation
        }
        if format == .ass || format == .ssa {
            guard !text.contains("{"), !text.contains("}"), !text.contains("\\") else { throw SubtitleTranslationError.invalidTranslation }
            return text
        }
        // A translator cannot introduce markup or entities into the document structure.
        return text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}

private struct TranslationPayload {
    let range: Range<String.Index>
    let ordinal: Int
    let styleName: String
}

private struct TranslationSourceLine {
    let range: Range<String.Index>
    let contentRange: Range<String.Index>
    let content: String
}

private struct TranslationSourceDocument {
    let payloads: [TranslationPayload]
    let preferredEOL: String

    init(text: String, format: SubtitleFormat) throws {
        guard [.srt, .ass, .ssa, .webVTT].contains(format) else { throw SubtitleTranslationError.unsupportedFormat }
        var lines: [TranslationSourceLine] = []
        var start = text.startIndex
        var preferred = "\n"
        var foundEOL = false
        var index = start
        while index < text.endIndex {
            if text[index] == "\n" || text[index] == "\r" || text[index] == "\r\n" {
                let next = text.index(after: index)
                if !foundEOL { preferred = String(text[index..<next]); foundEOL = true }
                lines.append(.init(range: start..<next, contentRange: start..<index, content: String(text[start..<index])))
                start = next
            }
            index = text.index(after: index)
        }
        if start < text.endIndex { lines.append(.init(range: start..<text.endIndex, contentRange: start..<text.endIndex, content: String(text[start...]))) }
        preferredEOL = preferred
        var payloads: [TranslationPayload] = []
        if format == .ass || format == .ssa {
            var inEvents = false
            var fields: [String] = []
            for line in lines {
                let trimmed = line.content.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))).lowercased()
                if trimmed.hasPrefix("[") { inEvents = trimmed == "[events]"; continue }
                guard inEvents else { continue }
                if trimmed.hasPrefix("format:"), let colon = line.content.firstIndex(of: ":") {
                    fields = line.content[line.content.index(after: colon)...].split(separator: ",", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    continue
                }
                guard trimmed.hasPrefix("dialogue:"), let colon = line.content.firstIndex(of: ":") else { continue }
                if fields.isEmpty {
                    fields = format == .ssa ? ["marked", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"] : ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
                }
                guard let textIndex = fields.firstIndex(of: "text"), textIndex == fields.count - 1 else {
                    throw SubtitleTranslationError.malformedDocument("ASS Text must be the final event field")
                }
                let bodyStart = line.content.index(after: colon)
                var cursor = bodyStart
                var valueRanges: [Range<String.Index>] = []
                for _ in 0..<textIndex {
                    guard let comma = line.content[cursor...].firstIndex(of: ",") else {
                        throw SubtitleTranslationError.malformedDocument("ASS Dialogue has fewer fields than Format")
                    }
                    valueRanges.append(cursor..<comma)
                    cursor = line.content.index(after: comma)
                }
                let style = fields.firstIndex(of: "style").flatMap { $0 < valueRanges.count ? String(line.content[valueRanges[$0]]).trimmingCharacters(in: .whitespaces) : nil } ?? ""
                let offset = line.content.distance(from: line.content.startIndex, to: cursor)
                let global = text.index(line.contentRange.lowerBound, offsetBy: offset)
                payloads.append(.init(range: global..<line.contentRange.upperBound, ordinal: payloads.count + 1, styleName: style))
            }
        } else {
            var bodyStart: String.Index?
            var bodyEnd: String.Index?
            var inMetadata = false
            func finish() {
                if let start = bodyStart, let end = bodyEnd, start < end {
                    payloads.append(.init(range: start..<end, ordinal: payloads.count + 1, styleName: ""))
                }
                bodyStart = nil; bodyEnd = nil
            }
            for line in lines {
                let trimmed = line.content.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
                if trimmed.isEmpty { finish(); inMetadata = false; continue }
                if format == .webVTT, bodyStart == nil,
                   trimmed == "STYLE" || trimmed == "REGION" || trimmed == "NOTE" || trimmed.hasPrefix("NOTE ") {
                    inMetadata = true
                }
                guard !inMetadata else { continue }
                if Self.isTiming(trimmed, format: format) {
                    finish()
                    bodyStart = line.range.upperBound
                    continue
                }
                if bodyStart != nil { bodyEnd = line.contentRange.upperBound }
            }
            finish()
        }
        guard !payloads.isEmpty else { throw SubtitleTranslationError.malformedDocument("no translatable dialogue/cues found") }
        self.payloads = payloads
    }

    private static func isTiming(_ line: String, format: SubtitleFormat) -> Bool {
        let stamp = format == .srt ? "[0-9]{1,}:[0-5][0-9]:[0-5][0-9][,.][0-9]{3}" : "(?:[0-9]{1,}:)?[0-5][0-9]:[0-5][0-9]\\.[0-9]{3}"
        return line.range(of: "^" + stamp + "[ \\t]+-->[ \\t]+" + stamp + "(?:[ \\t].*)?$", options: .regularExpression) != nil
    }
}

private struct TranslationBatchUnit {
    let key: String
    let text: String
    let isWholeCue: Bool
}

private enum TranslationSourceToken {
    case literal(String)
    case visible(prefix: String, text: String, suffix: String)
}

private struct TranslationPayloadPlan {
    let payload: TranslationPayload
    let tokens: [TranslationSourceToken]
    let skipReason: String?
    var visibleCount: Int { skipReason == nil ? tokens.reduce(0) { n, token in if case .visible = token { return n + 1 }; return n } : 0 }

    /// The cue as one plain sentence: visible runs joined, line-break markers as spaces, tags dropped.
    var wholeCuePlain: String {
        tokens.map { token -> String in
            switch token {
            case .visible(let prefix, let text, let suffix): return prefix + text + suffix
            case .literal(let text):
                if text.allSatisfy(\.isWhitespace) { return text.contains(where: \.isNewline) ? " " : text }
                return ["\\N", "\\n", "\\h"].contains(text) ? " " : ""
            }
        }.joined()
    }

    /// The texts a batch translator is asked for, in order: the whole cue when the options ask for it and it has several runs,
    /// else each visible run. The key is the one the cache of `translate` uses.
    func batchUnits(wholeCue: Bool) -> [TranslationBatchUnit] {
        guard visibleCount > 0 else { return [] }
        if wholeCue, visibleCount > 1 {
            let plain = wholeCuePlain
            return [.init(key: "\u{0}whole-cue:" + plain, text: plain, isWholeCue: true)]
        }
        return tokens.compactMap { token in
            if case .visible(_, let text, _) = token { return TranslationBatchUnit(key: text, text: text, isWholeCue: false) }
            return nil
        }
    }

    private static let tagRegex = try! NSRegularExpression(pattern: #"\{[^}]*\}|<[^>]*>|&(?:#[0-9]+|#x[0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]+);|\\[Nnh]|\r\n|\r|\n"#)

    init(payload: TranslationPayload, source: String, format: SubtitleFormat) {
        self.payload = payload
        let isASS = format == .ass || format == .ssa
        var result: [TranslationSourceToken] = []
        var cursor = source.startIndex
        var skip: String?
        func appendVisible(_ raw: Substring) {
            guard !raw.isEmpty else { return }
            let value = String(raw)
            guard let first = value.firstIndex(where: { !$0.isWhitespace }),
                  let last = value.lastIndex(where: { !$0.isWhitespace }) else {
                result.append(.literal(value)); return
            }
            let after = value.index(after: last)
            let visible = String(value[first..<after])
            // Pure punctuation, numbers and music symbols need no translation request.
            guard visible.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
                result.append(.literal(value)); return
            }
            result.append(.visible(prefix: String(value[..<first]), text: visible, suffix: String(value[after...])))
        }
        for match in Self.tagRegex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range, in: source) else { continue }
            appendVisible(source[cursor..<range.lowerBound])
            let literal = String(source[range])
            if isASS && literal.hasPrefix("{") {
                if literal.range(of: #"\\[kK](?:[fot])?[0-9]+"#, options: .regularExpression) != nil {
                    skip = "Karaoke timing is language-dependent; this cue is retained unchanged."
                }
                if literal.range(of: #"\\p[1-9][0-9]*"#, options: .regularExpression) != nil {
                    skip = "ASS vector drawing data is retained unchanged."
                }
            }
            result.append(.literal(literal))
            cursor = range.upperBound
        }
        appendVisible(source[cursor...])
        self.tokens = result
        self.skipReason = skip
    }
}
