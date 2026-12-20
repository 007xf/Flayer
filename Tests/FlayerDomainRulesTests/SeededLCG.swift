import Foundation

/// Deterministic 64-bit Linear Congruential Generator (Knuth MMIX parameters) for replayable
/// property-based and fuzz tests (CLAUDE.md 2.2).
///
/// Override the default seed at runtime via `FLAYER_FUZZ_SEED` (decimal or `0x`-prefixed hex)
/// to explore additional random trajectories without changing code.
struct SeededLCG: RandomNumberGenerator, Sendable {
    private(set) var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }

    mutating func nextBool(probability: Double = 0.5) -> Bool {
        nextDouble(in: 0...1) < probability
    }

    mutating func pick<T>(from items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }

    /// Generates an adversarial double including boundaries, subnormals, negatives, and non-finite values.
    mutating func nextInterestingDouble() -> Double {
        let bucket = nextInt(in: 0...15)
        switch bucket {
        case 0: return 0.0
        case 1: return -0.0
        case 2: return Double.nan
        case 3: return Double.infinity
        case 4: return -Double.infinity
        case 5: return Double.leastNonzeroMagnitude
        case 6: return -Double.leastNonzeroMagnitude
        case 7: return Double.greatestFiniteMagnitude
        case 8: return -Double.greatestFiniteMagnitude
        case 9: return nextDouble(in: -50.0...0.0)
        case 10: return nextDouble(in: 0.0...10.0)
        case 11: return nextDouble(in: 0.0...3_600.0)
        case 12: return nextDouble(in: 0.0...100_000.0)
        case 13: return Double(nextInt(in: 0...200))
        case 14: return Double(nextInt(in: 0...200)) + 0.5
        default: return nextDouble(in: 0.0...20.0)
        }
    }

    /// Generates a randomized Unicode string mixing ASCII, CJK, fullwidth forms, brackets,
    /// control characters, bidi overrides, path punctuation, combining marks, and emoji.
    mutating func nextAdversarialUnicodeString(maxLength: Int = 64) -> String {
        let pool: [String] = [
            "a", "B", "0", "9", " ", "\t", "\n", "\r\n", "\u{3000}", "\u{00A0}",
            "[", "]", "(", ")", "【", "】", "「", "」", "『", "』", "（", "）", "［", "］", "《", "》",
            "-", "—", "–", ":", "：", ".", "..", "...", "/", "\\", "*", "?", "\"", "<", ">", "|",
            "\u{0000}", "\u{0007}", "\u{001F}", "\u{007F}", "\u{0085}", "\u{009B}",
            "\u{202A}", "\u{202E}", "\u{2066}", "\u{2069}", "\u{200E}", "\u{200D}",
            "第", "集", "話", "话", "進", "擊", "的", "巨", "人", "臺", "灣", "後", "發", "麵", "龜",
            "０", "１", "２", "Ａ", "ｂ", "が", "か\u{3099}", "e\u{0301}", "É", "ﬁ", "①",
            "🎬", "👨\u{200D}👩\u{200D}👧\u{200D}👦", "🏳\u{FE0F}\u{200D}🌈"
        ]
        let length = nextInt(in: 0...maxLength)
        var out = ""
        out.reserveCapacity(length * 3)
        for _ in 0..<length {
            out.append(pick(from: pool))
        }
        return out
    }
}

enum DomainFuzzSeed {
    static func resolve(default defaultSeed: UInt64) -> UInt64 {
        guard let raw = ProcessInfo.processInfo.environment["FLAYER_FUZZ_SEED"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return defaultSeed
        }
        if raw.hasPrefix("0x") || raw.hasPrefix("0X"),
           let parsed = UInt64(raw.dropFirst(2), radix: 16)
        {
            return parsed
        }
        if let parsed = UInt64(raw, radix: 10) {
            return parsed
        }
        return defaultSeed
    }

    static func hex(_ seed: UInt64) -> String {
        "0x" + String(seed, radix: 16)
    }
}
