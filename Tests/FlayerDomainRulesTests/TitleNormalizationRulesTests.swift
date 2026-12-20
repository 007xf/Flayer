import Foundation
import Testing
import FlayerDomainRules

@Suite("TitleNormalizationRules pure domain tests")
struct TitleNormalizationRulesTests {
    // Independent naive reference bracket stripper for differential comparison.
    private static func naiveStripBrackets(_ normalized: String) -> String {
        var chars = Array(normalized.unicodeScalars)
        // Repeatedly remove innermost `[...]` pairs until none remain.
        while true {
            var lastOpen: Int?
            var removedRange: ClosedRange<Int>?
            for idx in 0..<chars.count {
                if chars[idx] == "[" {
                    lastOpen = idx
                } else if chars[idx] == "]", let open = lastOpen {
                    removedRange = open...idx
                    break
                }
            }
            if let range = removedRange {
                chars.removeSubrange(range)
            } else {
                break
            }
        }
        let cleaned = TitleNormalizationRules.sanitizeDisplayText(String(String.UnicodeScalarView(chars)))
        if !cleaned.isEmpty {
            return TitleNormalizationRules.normalizeTitle(cleaned)
        }
        let fallback = normalized.unicodeScalars.map { ($0 == "[" || $0 == "]") ? Unicode.Scalar(0x20)! : $0 }
        return TitleNormalizationRules.normalizeTitle(String(String.UnicodeScalarView(fallback)))
    }

    @Test func displaySanitizationStripsControlsAndBidiOverridesWhilePreservingEmoji() {
        let input = "  Hello\t\r\n\u{0000}\u{001F}\u{202E}World\u{2066}\u{3000}👨\u{200D}👩\u{200D}👧\u{200D}👦\u{007F}  "
        let cleaned = TitleNormalizationRules.sanitizeDisplayText(input)
        #expect(cleaned == "Hello World 👨\u{200D}👩\u{200D}👧\u{200D}👦")
        #expect(TitleNormalizationRules.sanitizeDisplayText(cleaned) == cleaned)
    }

    @Test func titleBracketsCJKAndEpisodeNormalization() {
        let raw = "  【字幕組】　進擊的巨人 （ ２０２４ ） ［ 1080P ］  "
        let normalized = TitleNormalizationRules.normalizeTitle(raw)
        #expect(normalized == "[字幕組] 進擊的巨人 (2024) [1080P]")
        #expect(TitleNormalizationRules.normalizeTitle(normalized) == normalized)

        let stripped = TitleNormalizationRules.stripBracketedTags(raw)
        #expect(stripped == "進擊的巨人 (2024)")
        #expect(TitleNormalizationRules.stripBracketedTags(stripped) == stripped)

        // Entirely bracketed titles preserve inner content via fallback.
        #expect(TitleNormalizationRules.stripBracketedTags("【千與千尋】") == "千與千尋")
        #expect(TitleNormalizationRules.stripBracketedTags("[[Nested Title]]") == "Nested Title")

        // Traditional & Simplified Chinese + diacritics fold to identical comparison keys.
        let tradKey = TitleNormalizationRules.canonicalMatchingKey("【官方】進擊的巨人 (2024)")
        let simpKey = TitleNormalizationRules.canonicalMatchingKey("[Fansub] 进击的巨人 2024")
        #expect(tradKey == simpKey)
        #expect(tradKey == "进击的巨人 2024")

        #expect(
            TitleNormalizationRules.canonicalMatchingKey("Café Amélie")
                == TitleNormalizationRules.canonicalMatchingKey("cafe amelie")
        )
        // Japanese kana voicing marks (dakuten) remain distinct.
        #expect(
            TitleNormalizationRules.canonicalMatchingKey("がっこう")
                != TitleNormalizationRules.canonicalMatchingKey("かっこう")
        )

        // Episode label cleanup.
        #expect(TitleNormalizationRules.normalizeEpisodeLabel("  -  第 ０１ 集  - ") == "第01集")
        #expect(TitleNormalizationRules.normalizeEpisodeLabel("【第 12 話】") == "[第12話]")
        #expect(TitleNormalizationRules.normalizeEpisodeLabel(" : EP   04 | ") == "EP 04")
        #expect(TitleNormalizationRules.normalizeEpisodeLabel("  ---  ") == "")
    }

    @Test func pathSegmentScrubbingNeutralizesTraversalForbiddenCharsAndByteLimits() {
        #expect(TitleNormalizationRules.sanitizePathSegment("../../etc/passwd") == "etc passwd")
        #expect(TitleNormalizationRules.sanitizePathSegment("/media/archive/season01/ep01.mkv") == "media archive season01 ep01.mkv")
        #expect(TitleNormalizationRules.sanitizePathSegment(".") == "untitled")
        #expect(TitleNormalizationRules.sanitizePathSegment("..") == "untitled")
        #expect(TitleNormalizationRules.sanitizePathSegment("...") == "untitled")
        #expect(TitleNormalizationRules.sanitizePathSegment(".hidden..file.") == "hidden.file")
        #expect(TitleNormalizationRules.sanitizePathSegment("a:b*c?d\"e<f>g|h\\i/j") == "a b c d e f g h i j")
        #expect(TitleNormalizationRules.sanitizePathSegment("   \0\u{202E}   ", fallback: "episode") == "episode")
        #expect(TitleNormalizationRules.sanitizePathSegment("...", fallback: "///...", maxUTF8Bytes: 1) == "u")

        // UTF-8 byte boundary truncation never splits multi-byte CJK or ZWJ emoji clusters.
        let cjk = String(repeating: "剧", count: 60) // 180 UTF-8 bytes
        let scrubbedCJK = TitleNormalizationRules.sanitizePathSegment(cjk, maxUTF8Bytes: 10)
        #expect(scrubbedCJK == "剧剧剧")
        #expect(scrubbedCJK.utf8.count == 9)

        let familyEmoji = "👨\u{200D}👩\u{200D}👧\u{200D}👦" // 25 UTF-8 bytes
        let clippedEmoji = TitleNormalizationRules.sanitizePathSegment("A\(familyEmoji)", maxUTF8Bytes: 10)
        #expect(clippedEmoji == "A")
        let fallbackEmoji = TitleNormalizationRules.sanitizePathSegment(familyEmoji, fallback: familyEmoji, maxUTF8Bytes: 4)
        #expect(fallbackEmoji == "unti")
    }

    @Test func seededPropertyIdempotencyAndPathSafetyInvariants() {
        let seed = DomainFuzzSeed.resolve(default: 0x5449_544C_4546_555A)
        var rng = SeededLCG(seed: seed)
        let forbiddenPathScalars = Set<UInt32>([0x2F, 0x5C, 0x3A, 0x2A, 0x3F, 0x22, 0x3C, 0x3E, 0x7C, 0x00])

        for iter in 0..<1_000 {
            let raw = rng.nextAdversarialUnicodeString(maxLength: 72)

            // 1. Display sanitization idempotency & control-free invariant.
            let d1 = TitleNormalizationRules.sanitizeDisplayText(raw)
            let d2 = TitleNormalizationRules.sanitizeDisplayText(d1)
            #expect(
                d1 == d2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) sanitizeDisplayText not idempotent raw=\(raw.debugDescription) d1=\(d1.debugDescription) d2=\(d2.debugDescription)"
            )
            #expect(!d1.contains("  "), "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) double space in \(d1.debugDescription)")

            // 2. Title normalization idempotency.
            let t1 = TitleNormalizationRules.normalizeTitle(raw)
            let t2 = TitleNormalizationRules.normalizeTitle(t1)
            #expect(
                t1 == t2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) normalizeTitle not idempotent raw=\(raw.debugDescription) t1=\(t1.debugDescription) t2=\(t2.debugDescription)"
            )

            // 3. Bracket stripping idempotency.
            let s1 = TitleNormalizationRules.stripBracketedTags(raw)
            let s2 = TitleNormalizationRules.stripBracketedTags(s1)
            #expect(
                s1 == s2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) stripBracketedTags not idempotent raw=\(raw.debugDescription) s1=\(s1.debugDescription) s2=\(s2.debugDescription)"
            )

            // 4. CJK normalization idempotency.
            let c1 = TitleNormalizationRules.normalizeCJK(raw)
            let c2 = TitleNormalizationRules.normalizeCJK(c1)
            #expect(
                c1 == c2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) normalizeCJK not idempotent raw=\(raw.debugDescription) c1=\(c1.debugDescription) c2=\(c2.debugDescription)"
            )

            // 5. Matching key idempotency.
            let k1 = TitleNormalizationRules.canonicalMatchingKey(raw)
            let k2 = TitleNormalizationRules.canonicalMatchingKey(k1)
            #expect(
                k1 == k2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) canonicalMatchingKey not idempotent raw=\(raw.debugDescription) k1=\(k1.debugDescription) k2=\(k2.debugDescription)"
            )

            // 6. Episode label normalization idempotency.
            let e1 = TitleNormalizationRules.normalizeEpisodeLabel(raw)
            let e2 = TitleNormalizationRules.normalizeEpisodeLabel(e1)
            #expect(
                e1 == e2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) normalizeEpisodeLabel not idempotent raw=\(raw.debugDescription) e1=\(e1.debugDescription) e2=\(e2.debugDescription)"
            )

            // 7. Path segment scrubbing idempotency & hard filesystem safety invariants.
            let limit = rng.nextInt(in: 1...64)
            let p1 = TitleNormalizationRules.sanitizePathSegment(raw, maxUTF8Bytes: limit)
            let p2 = TitleNormalizationRules.sanitizePathSegment(p1, maxUTF8Bytes: limit)
            #expect(
                p1 == p2,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) limit=\(limit) sanitizePathSegment not idempotent raw=\(raw.debugDescription) p1=\(p1.debugDescription) p2=\(p2.debugDescription)"
            )
            #expect(!p1.isEmpty && p1 != "." && p1 != "..", "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) unsafe segment \(p1.debugDescription)")
            #expect(!p1.hasPrefix(".") && !p1.hasSuffix("."), "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) leading/trailing dot in \(p1.debugDescription)")
            #expect(!p1.hasPrefix(" ") && !p1.hasSuffix(" "), "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) leading/trailing space in \(p1.debugDescription)")
            #expect(!p1.contains(".."), "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) double-dot in \(p1.debugDescription)")
            #expect(!p1.contains("  "), "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) double-space in \(p1.debugDescription)")
            #expect(p1.utf8.count <= limit, "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) utf8 \(p1.utf8.count) > \(limit)")
            for scalar in p1.unicodeScalars {
                let v = scalar.value
                #expect(
                    !forbiddenPathScalars.contains(v)
                        && v > 0x1F
                        && !(v >= 0x7F && v <= 0x9F)
                        && !(v >= 0x202A && v <= 0x202E)
                        && !(v >= 0x2066 && v <= 0x2069),
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) forbidden scalar U+\(String(v, radix: 16)) in \(p1.debugDescription)"
                )
            }
        }
    }

    @Test func differentialBracketStrippingMatchesNaiveOracle() {
        let seed = DomainFuzzSeed.resolve(default: 0x4252_4143_4B45_5431)
        var rng = SeededLCG(seed: seed)
        let tokens = ["[", "]", "【", "】", "(", ")", " ", "a", "b", "1", "集"]

        for iter in 0..<400 {
            let length = rng.nextInt(in: 0...40)
            var raw = ""
            for _ in 0..<length {
                raw.append(rng.pick(from: tokens))
            }
            let normalized = TitleNormalizationRules.normalizeTitle(raw)
            let actual = TitleNormalizationRules.stripBracketedTags(raw)
            let expected = Self.naiveStripBrackets(normalized)
            #expect(
                actual == expected,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) raw=\(raw.debugDescription) actual=\(actual.debugDescription) expected=\(expected.debugDescription)"
            )
        }
    }

    @Test func pathologicalExtremeLengthInputsRemainLinearWithZeroBacktracking() {
        // 100k unbalanced opens + content + unmatched closes (classic regex ReDoS trigger).
        let unclosedOpens = String(repeating: "[", count: 50_000) + "Title"
        let strippedOpens = TitleNormalizationRules.stripBracketedTags(unclosedOpens)
        #expect(strippedOpens == unclosedOpens)

        let deepNested = String(repeating: "[", count: 25_000) + "inner" + String(repeating: "]", count: 25_000) + " Outer"
        #expect(TitleNormalizationRules.stripBracketedTags(deepNested) == "Outer")

        let repeatedTags = String(repeating: "[tag]", count: 15_000) + " Final Title"
        #expect(TitleNormalizationRules.stripBracketedTags(repeatedTags) == "Final Title")

        let whitespaceFlood = String(repeating: " \t\n\u{3000}", count: 25_000) + "Episode 01" + String(repeating: " ", count: 25_000)
        #expect(TitleNormalizationRules.normalizeTitle(whitespaceFlood) == "Episode 01")

        let traversalFlood = String(repeating: "../", count: 30_000) + "archive_clip"
        #expect(TitleNormalizationRules.sanitizePathSegment(traversalFlood) == "archive_clip")
    }
}
