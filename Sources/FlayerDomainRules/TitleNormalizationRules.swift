import Foundation

/// Pure linear-time title, episode, CJK, and path-segment normalization rules.
///
/// Every entry point is single-pass or bounded linear time (`O(n)`), uses zero regular expressions
/// (eliminating catastrophic backtracking / ReDoS), carries no mutable global state, and is idempotent.
public enum TitleNormalizationRules {
    /// Default fallback used when a scrubbed path segment would otherwise be empty or unsafe.
    public static let defaultPathSegmentFallback = "untitled"

    /// Default UTF-8 byte ceiling for scrubbed path segments (well below APFS/POSIX 255-byte limits).
    public static let defaultMaxPathSegmentUTF8Bytes = 128

    /// Sanitizes untrusted display text by stripping C0/C1/DEL control scalars and Unicode bidi
    /// override/embedding/isolate controls (`U+202A...U+202E`, `U+2066...U+2069`), normalizing
    /// line breaks, tabs, ideographic spaces, and non-breaking spaces to single ASCII spaces,
    /// and trimming leading/trailing whitespace.
    ///
    /// Preserves directional marks (`U+200E`, `U+200F`, `U+061C`), ZWJ (`U+200D`), and ZWNJ (`U+200C`)
    /// required by real scripts and emoji sequences.
    public static func sanitizeDisplayText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var pendingSpace = false

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if isSpaceOrBreak(v) {
                if !out.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if isStrippedControl(v) {
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(scalar)
        }
        return String(out)
    }

    /// Normalizes a media title for display and downstream parsing:
    /// 1. Strips control and bidi override scalars and collapses whitespace.
    /// 2. Normalizes CJK/fullwidth brackets (`【】「」『』［］〔〕《》` -> `[]`, `（）` -> `()`),
    ///    fullwidth ASCII letters/digits/colons/dashes, and typographic dashes.
    /// 3. Removes spaces directly inside brackets (`[ foo ]` -> `[foo]`, `( 2024 )` -> `(2024)`).
    /// 4. Returns NFC-normalized Unicode text.
    public static func normalizeTitle(_ text: String) -> String {
        let sanitized = sanitizeDisplayText(text)
        guard !sanitized.isEmpty else { return "" }

        var mapped = String.UnicodeScalarView()
        mapped.reserveCapacity(sanitized.unicodeScalars.count)
        for scalar in sanitized.unicodeScalars {
            mapped.append(normalizeScalar(scalar))
        }

        let tightened = tightenBracketSpaces(mapped)
        return String(tightened).precomposedStringWithCanonicalMapping
    }

    /// Removes balanced `[...]` bracketed tags (including normalized CJK brackets such as `【...】`)
    /// in strict linear `O(n)` time using a stack matcher.
    ///
    /// If stripping matched bracket blocks leaves no non-whitespace content (for example `"[Title]"`),
    /// falls back to stripping the bracket delimiters themselves so the inner text is preserved.
    public static func stripBracketedTags(_ text: String) -> String {
        let normalized = normalizeTitle(text)
        guard !normalized.isEmpty else { return "" }
        let scalars = Array(normalized.unicodeScalars)
        let count = scalars.count

        // Record matched `[...]` spans using a single stack pass.
        var stack: [Int] = []
        var removed = [Bool](repeating: false, count: count)
        var matchedSpans: [(Int, Int)] = []

        for idx in 0..<count {
            let s = scalars[idx]
            if s == "[" {
                stack.append(idx)
            } else if s == "]", let openIdx = stack.popLast() {
                // Only record top-level spans or spans when stack becomes smaller;
                // marking via difference array below keeps total cost strictly O(n).
                matchedSpans.append((openIdx, idx))
            }
        }

        if matchedSpans.isEmpty {
            return normalized
        }

        var diff = [Int](repeating: 0, count: count + 1)
        for (start, end) in matchedSpans {
            diff[start] += 1
            diff[end + 1] -= 1
        }
        var depth = 0
        for idx in 0..<count {
            depth += diff[idx]
            if depth > 0 {
                removed[idx] = true
            }
        }

        var kept = String.UnicodeScalarView()
        kept.reserveCapacity(count)
        for idx in 0..<count where !removed[idx] {
            kept.append(scalars[idx])
        }

        let stripped = sanitizeDisplayText(String(kept))
        if !stripped.isEmpty {
            let tightened = tightenBracketSpaces(stripped.unicodeScalars)
            return String(tightened).precomposedStringWithCanonicalMapping
        }

        // Fallback when the entire input was bracketed: drop `[` and `]` delimiters, keep content.
        var fallback = String.UnicodeScalarView()
        fallback.reserveCapacity(count)
        for scalar in scalars {
            if scalar == "[" || scalar == "]" {
                fallback.append(" ")
            } else {
                fallback.append(scalar)
            }
        }
        let cleanedFallback = sanitizeDisplayText(String(fallback))
        let tightenedFallback = tightenBracketSpaces(cleanedFallback.unicodeScalars)
        return String(tightenedFallback).precomposedStringWithCanonicalMapping
    }

    /// Normalizes Traditional Chinese ideographs to Simplified Chinese using Foundation's ICU
    /// `Hant-Hans` transform after NFKC compatibility normalization, returning NFC text.
    /// Non-CJK ASCII text returns without invoking ICU transforms.
    public static func normalizeCJK(_ text: String) -> String {
        let sanitized = sanitizeDisplayText(text)
        guard !sanitized.isEmpty else { return "" }
        if sanitized.utf8.allSatisfy({ $0 < 128 }) {
            return sanitized
        }
        let compatibility = sanitized.precomposedStringWithCompatibilityMapping
        let hasHan = compatibility.unicodeScalars.contains(where: isHanIdeograph)
        let simplified: String
        if hasHan {
            simplified = compatibility.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? compatibility
        } else {
            simplified = compatibility
        }
        return sanitizeDisplayText(simplified).precomposedStringWithCanonicalMapping
    }

    /// Produces a canonical, case-folded, CJK-simplified, diacritic-folded comparison key
    /// suitable for title matching. Tokens are single-space-separated alphanumeric runs.
    public static func canonicalMatchingKey(_ text: String) -> String {
        let untagged = stripBracketedTags(text)
        guard !untagged.isEmpty else { return "" }

        let compatibility = untagged.precomposedStringWithCompatibilityMapping
        let hasHan = compatibility.unicodeScalars.contains(where: isHanIdeograph)
        let cjkFolded: String
        if hasHan {
            cjkFolded = compatibility.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? compatibility
        } else {
            cjkFolded = compatibility
        }

        let lowered = cjkFolded.lowercased()

        // Strip combining marks attached to Latin letters while preserving CJK kana voicing marks.
        var strippedMarks = String.UnicodeScalarView()
        strippedMarks.reserveCapacity(lowered.unicodeScalars.count)
        var lastWasLatin = false
        for scalar in lowered.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark, lastWasLatin {
                continue
            }
            strippedMarks.append(scalar)
            lastWasLatin = scalar.value < 0x0250
        }
        let precomposed = String(strippedMarks).precomposedStringWithCanonicalMapping

        var tokens: [String] = []
        var current = ""
        for character in precomposed {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens.joined(separator: " ")
    }

    /// Normalizes an episode label (e.g. `"  第 ０１ 集  "` -> `"第01集"`, `" - EP  02 - "` -> `"EP 02"`).
    /// Linear-time, idempotent, and safe on arbitrary Unicode.
    public static func normalizeEpisodeLabel(_ text: String) -> String {
        var normalized = normalizeTitle(text)
        guard !normalized.isEmpty else { return "" }

        // Trim leading and trailing standalone separator punctuation (`-`, `:`, `|`, `/`).
        normalized = trimBoundarySeparators(normalized)
        guard !normalized.isEmpty else { return "" }

        // Compact spaces inside CJK ordinal episode forms: `"第 01 集"` -> `"第01集"`.
        return compactCJKEpisodeSpaces(normalized).precomposedStringWithCanonicalMapping
    }

    /// Scrubs arbitrary untrusted text into a safe, single filesystem path segment.
    ///
    /// Guarantees:
    /// - Never empty, never `"."` or `".."`, and never begins or ends with `"."` or whitespace.
    /// - Contains zero path separators (`/` or `\`), zero NUL/control/bidi-override scalars,
    ///   zero consecutive `".."`, and zero cross-platform forbidden punctuation (`: * ? " < > |`).
    /// - UTF-8 byte length never exceeds `max(1, maxUTF8Bytes)` and never splits a grapheme cluster.
    /// - Strictly idempotent: calling again with the same parameters returns the exact same string.
    public static func sanitizePathSegment(
        _ raw: String,
        fallback: String = defaultPathSegmentFallback,
        maxUTF8Bytes: Int = defaultMaxPathSegmentUTF8Bytes
    ) -> String {
        let limit = max(1, maxUTF8Bytes)
        let candidate = scrubSegmentCore(raw, maxUTF8Bytes: limit)
        if !candidate.isEmpty {
            return candidate
        }
        let scrubbedFallback = scrubSegmentCore(fallback, maxUTF8Bytes: limit)
        if !scrubbedFallback.isEmpty {
            return scrubbedFallback
        }
        let defaultCandidate = scrubSegmentCore(defaultPathSegmentFallback, maxUTF8Bytes: limit)
        if !defaultCandidate.isEmpty {
            return defaultCandidate
        }
        return "_"
    }

    // MARK: - Private Linear-Time Helpers

    private static func isSpaceOrBreak(_ value: UInt32) -> Bool {
        switch value {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680,
             0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    private static func isStrippedControl(_ value: UInt32) -> Bool {
        if value <= 0x1F || (value >= 0x7F && value <= 0x9F) {
            return true
        }
        // Unicode bidi embedding/override (LRE..RLO) and isolate (LRI..PDI) controls.
        if (value >= 0x202A && value <= 0x202E) || (value >= 0x2066 && value <= 0x2069) {
            return true
        }
        return false
    }

    private static func isHanIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x20000...0x2FA1F).contains(v)
    }

    private static func normalizeScalar(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let v = scalar.value
        // Fullwidth ASCII digits and letters (`０`..`９`, `Ａ`..`Ｚ`, `ａ`..`ｚ`) -> ASCII.
        if (0xFF10...0xFF19).contains(v)
            || (0xFF21...0xFF3A).contains(v)
            || (0xFF41...0xFF5A).contains(v)
        {
            return Unicode.Scalar(v - 0xFEE0)!
        }
        switch v {
        // CJK & fullwidth opening square/corner/angle brackets -> `[`
        case 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0xFF3B:
            return "["
        // CJK & fullwidth closing square/corner/angle brackets -> `]`
        case 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0xFF3D:
            return "]"
        // Fullwidth parentheses -> `(` / `)`
        case 0xFF08:
            return "("
        case 0xFF09:
            return ")"
        // Fullwidth colon -> `:`
        case 0xFF1A:
            return ":"
        // Fullwidth / typographic dashes -> `-`
        case 0x2013, 0x2014, 0x2212, 0xFF0D:
            return "-"
        default:
            return scalar
        }
    }

    private static func tightenBracketSpaces(_ scalars: String.UnicodeScalarView) -> String.UnicodeScalarView {
        var out: [Unicode.Scalar] = []
        out.reserveCapacity(scalars.count)
        for scalar in scalars {
            if scalar == " " {
                if let last = out.last, last == "[" || last == "(" || last == " " {
                    continue
                }
                if out.isEmpty {
                    continue
                }
                out.append(scalar)
            } else if scalar == "]" || scalar == ")" {
                if out.last == " " {
                    out.removeLast()
                }
                out.append(scalar)
            } else {
                out.append(scalar)
            }
        }
        while out.last == " " {
            out.removeLast()
        }
        return String.UnicodeScalarView(out)
    }

    private static func trimBoundarySeparators(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && isBoundarySeparator(scalars[start]) {
            start += 1
        }
        while end > start && isBoundarySeparator(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return "" }
        return String(String.UnicodeScalarView(scalars[start..<end]))
    }

    private static func isBoundarySeparator(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "-" || scalar == ":" || scalar == "|" || scalar == "/"
    }

    private static func compactCJKEpisodeSpaces(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 3 else { return text }
        var out: [Unicode.Scalar] = []
        out.reserveCapacity(scalars.count)

        for idx in 0..<scalars.count {
            let current = scalars[idx]
            if current == " ",
               let prev = out.last,
               idx + 1 < scalars.count
            {
                let next = scalars[idx + 1]
                // `"第 01"` -> `"第01"` (U+7B2C = 第)
                if prev.value == 0x7B2C && isASCIIDigit(next) {
                    continue
                }
                // `"01 集"` -> `"01集"` (集/话/話/回/期/章/卷/季)
                if isASCIIDigit(prev) && isCJKEpisodeUnit(next) {
                    continue
                }
            }
            out.append(current)
        }
        return String(String.UnicodeScalarView(out))
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func isCJKEpisodeUnit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x96C6, // 集
             0x8BDD, // 话
             0x8A71, // 話
             0x56DE, // 回
             0x671F, // 期
             0x7AE0, // 章
             0x5377, // 卷
             0x5B63: // 季
            return true
        default:
            return false
        }
    }

    private static func scrubSegmentCore(_ raw: String, maxUTF8Bytes: Int) -> String {
        guard !raw.isEmpty else { return "" }
        var buffer = String.UnicodeScalarView()
        buffer.reserveCapacity(raw.unicodeScalars.count)
        var pendingSpace = false
        var lastWasDot = false

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if isStrippedControl(v) {
                continue
            }
            if isSpaceOrBreak(v) || isForbiddenPathScalar(v) {
                if !buffer.isEmpty {
                    pendingSpace = true
                }
                lastWasDot = false
                continue
            }
            if v == 0x2E { // '.'
                // Never allow leading dots, consecutive `..`, or dots immediately following whitespace/separators.
                if buffer.isEmpty || lastWasDot || pendingSpace {
                    continue
                }
                buffer.append(".")
                lastWasDot = true
                continue
            }
            if pendingSpace {
                buffer.append(" ")
                pendingSpace = false
            }
            buffer.append(scalar)
            lastWasDot = false
        }

        let cleaned = trimLeadingAndTrailingDotsAndSpaces(String(buffer).precomposedStringWithCanonicalMapping)
        guard !cleaned.isEmpty else { return "" }

        let truncated = truncateOnGraphemeBoundary(cleaned, maxUTF8Bytes: maxUTF8Bytes)
        return trimLeadingAndTrailingDotsAndSpaces(truncated)
    }

    private static func isForbiddenPathScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x2F, // /
             0x5C, // \
             0x3A, // :
             0x2A, // *
             0x3F, // ?
             0x22, // "
             0x3C, // <
             0x3E, // >
             0x7C: // |
            return true
        default:
            return false
        }
    }

    private static func trimLeadingAndTrailingDotsAndSpaces(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && (scalars[start] == " " || scalars[start] == ".") {
            start += 1
        }
        while end > start && (scalars[end - 1] == " " || scalars[end - 1] == ".") {
            end -= 1
        }
        guard start < end else { return "" }
        return String(String.UnicodeScalarView(scalars[start..<end]))
    }

    private static func truncateOnGraphemeBoundary(_ text: String, maxUTF8Bytes: Int) -> String {
        if text.utf8.count <= maxUTF8Bytes {
            return text
        }
        var out = ""
        out.reserveCapacity(min(text.utf8.count, maxUTF8Bytes))
        var byteCount = 0
        for character in text {
            let charBytes = character.utf8.count
            if byteCount + charBytes > maxUTF8Bytes {
                break
            }
            out.append(character)
            byteCount += charBytes
        }
        return out
    }
}
