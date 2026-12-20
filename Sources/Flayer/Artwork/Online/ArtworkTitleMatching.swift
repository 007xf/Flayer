import Foundation

/// Tolerant reading of a service's JSON: a missing or mistyped field is nil, never a crash.
enum ArtworkJSON {
    static func root(_ data: Data) -> Any? {
        guard !data.isEmpty, data.count <= ArtworkNetworkPolicy.jsonByteLimit else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(512))
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? { (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil } }

    /// `2013-04-07` and `2013` both give 2013.
    static func year(_ value: Any?) -> Int? {
        guard let text = string(value), text.count >= 4, let year = Int(text.prefix(4)), (1870...2200).contains(year) else { return nil }
        return year
    }
}

/// One answer of a service that might be the title asked about.
struct ArtworkCandidate {
    var providerID: String
    /// Every name the service gives for the candidate, the one to show first.
    var names: [String]
    var year: Int?
    var imageText: String?
    /// The candidate is the right kind of thing for the query (an anime for an anime, a show for a series, ...).
    var kindMatches: Bool
    /// The service says the candidate is a series (a show, an anime series) and not a film. nil: as the query's kind says.
    var isSeries: Bool? = nil
}

/// A title reduced to what the comparison needs: the words, the instalment number and the season.
///
/// Sequel and season numbers are compared as numbers whatever their spelling. A roman numeral from II to XX standing
/// as a separate word at the end of a title or before a subtitle ("Paper Lanterns II"), "Part Two" / "Part 2" /
/// "Pt. 2", a trailing Arabic number ("Paper Lanterns 2", "星河旅人2") and full-width digits all give the same
/// `number`. A season marker ("第2季", "第二季", "Season 2", "S2", "2nd Season") gives `season` and is taken out of the
/// words, so the series and one of its seasons share their words.
struct ArtworkTitleForm: Equatable {
    /// Letters and digits only, folded as `ArtworkTitleMatcher.normalize` does, with the markers removed.
    var core: String
    /// The instalment number written as a roman numeral, a part, or a trailing number.
    var number: Int?
    /// The season written as a season marker.
    var season: Int?
}

/// The confidence rule of the online providers, shared by all three clients.
///
/// A candidate is accepted when
///  1. its best name (title, original title, Chinese name, ... as the service returns them) has a normalised-title
///     similarity of at least `threshold` (0.85) with the title asked for or with its alternate title (the other half
///     of a dual-title name),
///  2. the numbers in the two titles are the same, however they are written (so "Toy Story 2" never answers
///     "Toy Story 3" and "Paper Lanterns II" never answers "Paper Lanterns"; "X 2" and "X II" agree),
///  3. the years agree when both sides have a year: for a film they differ by at most one; for a series or an anime the
///     year of the file may be any year from the year before the premiere onwards (a later season carries a later
///     year),
///  4. its kind agrees with the kind asked for when that kind is known.
/// Among the accepted candidates the highest similarity wins; then the entry whose season is the one asked for, the
/// year nearest to the one asked for, then the service's own order, decide ties.
///
/// A season marker in the title asked for is not a sequel number. When the candidate is the series itself (no season in
/// its name) the season is ignored; when the service lists seasons as separate entries ("X 第二季", "X 2nd Season") the
/// entry whose season equals the one asked for is preferred to the series entry and any other season is refused.
///
/// Similarity is `1 - editDistance / longerLength` on the normalised titles (Unicode compatibility folding, case, accents
/// and width removed, a leading "the" and everything that is not a letter or a digit dropped, so Latin and CJK titles are
/// compared by the same rule). 0.85 is the value at which one wrong character is still tolerated in a title of seven or
/// more characters and two in a title of fourteen, which absorbs punctuation, spelling and transliteration variants, but
/// not a sequel or a spin-off with a short extra word ("Alien" and "Aliens" are 0.83 apart, "Cars" and "Cars 2" differ
/// in their numbers, "进击的巨人" and "进击的巨人 最终季" are 0.63 apart).
enum ArtworkTitleMatcher {
    static let threshold = 0.85

    static func normalize(_ text: String) -> String {
        tokens(of: fold(stripTrailingYear(text)))
    }

    /// Compatibility folding (full-width forms, ligatures), lower case, and Traditional Chinese characters turned into
    /// Simplified ones with the system's transform, so both scripts compare equal. Only the comparison sees the result;
    /// what is sent to a service is the title as it is.
    private static func fold(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        guard folded.unicodeScalars.contains(where: isIdeograph) else { return folded }
        return folded.applyingTransform(traditionalToSimplified, reverse: false) ?? folded
    }

    private static let traditionalToSimplified = StringTransform("Hant-Hans")

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value) || (0x20000...0x2FA1F).contains(scalar.value)
    }

    /// Accents removed from Latin letters only (the voicing marks of Japanese kana are part of the letter), then only
    /// letters and digits kept, and a leading "the" dropped.
    private static func tokens(of folded: String) -> String {
        var kept = String.UnicodeScalarView()
        var lastWasLatin = false
        for scalar in folded.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark, lastWasLatin { continue }
            kept.append(scalar)
            lastWasLatin = scalar.value < 0x0250
        }
        let cleaned = String(kept).precomposedStringWithCanonicalMapping
        var parts: [String] = []
        var current = ""
        for character in cleaned {
            if character.isLetter || character.isNumber { current.append(character) }
            else if !current.isEmpty { parts.append(current); current = "" }
        }
        if !current.isEmpty { parts.append(current) }
        if parts.count > 1, parts[0] == "the" { parts.removeFirst() }
        return parts.joined()
    }

    /// "Night Shift (2015)" -> "Night Shift".
    static func stripTrailingYear(_ text: String) -> String {
        guard let range = text.range(of: #"\s*[\(（\[]\s*(18|19|20)\d{2}\s*[\)）\]]\s*$"#, options: .regularExpression) else { return text }  // l10n-ignore
        let stripped = String(text[..<range.lowerBound])
        return stripped.isEmpty ? text : stripped
    }

    // MARK: Sequel and season markers

    private enum MarkerKind { case season, number }

    private static let englishNumbers: [String: Int] = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10]
    private static let ordinalWords: [String: Int] = ["first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10]
    private static let romanNumerals: [String: Int] = ["ii": 2, "iii": 3, "iv": 4, "v": 5, "vi": 6, "vii": 7, "viii": 8, "ix": 9, "x": 10, "xi": 11, "xii": 12,
                                                       "xiii": 13, "xiv": 14, "xv": 15, "xvi": 16, "xvii": 17, "xviii": 18, "xix": 19, "xx": 20]
    private static let chineseDigits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]  // l10n-ignore

    /// Where a marker may stand: at the end of the title or before a subtitle (a colon, a dash, a tilde, a bracket).
    private static let boundary = #"(?=\s*(?:$|[:：~～〜–—(\[（【「『]|-\s|-$))"#  // l10n-ignore
    private static let start = #"(?:^|(?<=\s))"#
    private static let westernNumber = #"([0-9]{1,2}|one|two|three|four|five|six|seven|eight|nine|ten)"#
    private static let chineseNumber = #"([0-9]{1,2}|[零一二两三四五六七八九十]{1,3})"#  // l10n-ignore
    private static let romanWord = "(" + romanNumerals.keys.sorted { $0.count > $1.count }.joined(separator: "|") + ")"

    /// In priority order: seasons first, then parts, roman numerals, and last a bare trailing number.
    private static let markerPatterns: [(kind: MarkerKind, regex: NSRegularExpression)] = {
        let table: [(MarkerKind, String)] = [
            (.season, #"第\s*"# + chineseNumber + #"\s*[季期]"# + boundary),  // l10n-ignore
            (.season, start + #"season\s*\.?\s*"# + westernNumber + boundary),
            (.season, start + #"s0?([0-9]{1,2})"# + boundary),
            (.season, start + #"([0-9]{1,2})\s*(?:st|nd|rd|th)\s+season"# + boundary),
            (.season, start + #"(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)\s+season"# + boundary),
            (.number, start + #"(?:part|pt)\s*\.?\s*(?:"# + westernNumber + "|" + romanWord + #")"# + boundary),
            (.number, #"第\s*"# + chineseNumber + #"\s*部"# + boundary),  // l10n-ignore
            (.number, #"(?<=\s)"# + romanWord + boundary),
            (.number, #"(?<=\s|[\p{Han}\p{Hiragana}\p{Katakana}])([0-9]{1,2})"# + boundary),
        ]
        return table.compactMap { kind, pattern in (try? NSRegularExpression(pattern: pattern, options: [])).map { (kind, $0) } }
    }()

    private static func value(of text: String) -> Int? {
        if let number = Int(text) { return (1...99).contains(number) ? number : nil }
        if let number = englishNumbers[text] ?? ordinalWords[text] ?? romanNumerals[text] { return number }
        guard text.allSatisfy({ chineseDigits[$0] != nil || $0 == "十" }) else { return nil }  // l10n-ignore
        if let ten = text.firstIndex(of: "十") {  // l10n-ignore
            let tens = text[..<ten], ones = text[text.index(after: ten)...]
            guard tens.count <= 1, ones.count <= 1, !ones.contains("十") else { return nil }  // l10n-ignore
            return (tens.first.flatMap { chineseDigits[$0] } ?? 1) * 10 + (ones.first.flatMap { chineseDigits[$0] } ?? 0)
        }
        return text.count == 1 ? chineseDigits[text.first!].flatMap { $0 > 0 ? $0 : nil } : nil
    }

    static func form(of text: String) -> ArtworkTitleForm {
        var work = fold(stripTrailingYear(text))
        var season: Int?, number: Int?
        for _ in 0..<4 {
            var removed = false
            for (kind, regex) in markerPatterns {
                let whole = NSRange(work.startIndex..., in: work)
                guard let match = regex.firstMatch(in: work, options: [], range: whole), let full = Range(match.range, in: work) else { continue }
                var found: Int?
                for group in 1..<match.numberOfRanges {
                    if let range = Range(match.range(at: group), in: work), !range.isEmpty { found = value(of: String(work[range])); break }
                }
                guard let found else { continue }
                var rest = work
                rest.removeSubrange(full)
                // A title that is nothing but a marker keeps it.
                guard rest.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                if kind == .season { guard season == nil else { continue }; season = found }
                else { guard number == nil else { continue }; number = found }
                work = rest
                removed = true
                break
            }
            if !removed { break }
        }
        return ArtworkTitleForm(core: tokens(of: work), number: number, season: season)
    }

    private static func digitRuns(in text: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for character in text {
            if character.isASCII, character.isNumber { current.append(character) }
            else if !current.isEmpty { runs.append(current); current = "" }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// How a title asked for and one name of a candidate compare.
    struct Comparison: Equatable {
        var similarity: Double
        /// The name carries the very season the title asked for.
        var seasonMatches: Bool
        /// Both query and name carry the same instalment number directly (without converting a bare number to a season).
        var exactNumber: Bool = false
    }

    /// nil when the two cannot be the same title: no words, other numbers, other seasons.
    static func compare(_ a: String, _ b: String) -> Comparison? {
        compare(form(of: a), form(of: b))
    }

    static func compare(_ query: ArtworkTitleForm, _ name: ArtworkTitleForm) -> Comparison? {
        guard !query.core.isEmpty, !name.core.isEmpty, digitRuns(in: query.core) == digitRuns(in: name.core) else { return nil }
        let exactNumber = query.season == nil && name.season == nil && query.number != nil && query.number == name.number
        var (queryNumber, queryMarker) = (query.number, query.season)
        var (nameNumber, nameMarker) = (name.number, name.season)
        // A bare number on one side stands for the season the other side spells as a season.
        if queryMarker == nil, nameMarker != nil { queryMarker = queryNumber; queryNumber = nil }
        if nameMarker == nil, queryMarker != nil, nameNumber != nil { nameMarker = nameNumber; nameNumber = nil }
        guard queryNumber == nameNumber else { return nil }
        var seasonMatches = false
        switch (queryMarker, nameMarker) {
        case let (asked?, listed?): guard asked == listed else { return nil }; seasonMatches = true
        case (nil, _?): return nil
        case (_?, nil), (nil, nil): break
        }
        if query.core == name.core { return Comparison(similarity: 1, seasonMatches: seasonMatches, exactNumber: exactNumber) }
        let x = Array(query.core), y = Array(name.core)
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var row = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            previous = row
        }
        return Comparison(similarity: 1 - Double(previous[y.count]) / Double(max(x.count, y.count)), seasonMatches: seasonMatches, exactNumber: exactNumber)
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        compare(a, b)?.similarity ?? 0
    }

    static func similarity(of title: String, toAnyOf names: [String]) -> Double {
        names.map { similarity(title, $0) }.max() ?? 0
    }

    /// A film is within one year of the file's year. A series is accepted from the year before its premiere onwards: the
    /// file of a later season has a later year, one of an earlier year is another show.
    static func yearAgrees(_ query: Int?, _ candidate: Int?, series: Bool = false) -> Bool {
        guard let query, let candidate else { return true }
        return series ? query >= candidate - 1 : abs(query - candidate) <= 1
    }

    private static func isBetterComparison(_ lhs: Comparison, than rhs: Comparison, preferExactNumber: Bool) -> Bool {
        if abs(lhs.similarity - rhs.similarity) > 1e-9 { return lhs.similarity > rhs.similarity }
        if preferExactNumber, lhs.exactNumber != rhs.exactNumber { return lhs.exactNumber }
        if lhs.seasonMatches != rhs.seasonMatches { return lhs.seasonMatches }
        return false
    }

    /// The best comparison of either title asked for with any name of the candidate.
    private static func bestComparison(_ queries: [ArtworkTitleForm], names: [ArtworkTitleForm], preferExactNumber: Bool = false) -> Comparison? {
        var best: Comparison?
        for (query, name) in queries.flatMap({ query in names.map { (query, $0) } }) {
            guard let result = compare(query, name), result.similarity >= threshold else { continue }
            if let current = best {
                if isBetterComparison(result, than: current, preferExactNumber: preferExactNumber) { best = result }
            } else { best = result }
        }
        return best
    }

    /// The accepted candidate with the highest similarity and its comparison breakdown, or nil.
    /// When `query.composite` is set, enforces the strict D2.4 composite acceptance rule instead of similarity ratios (D3.5).
    /// When `preferExactNumber` is true (opt-in for the 0.7.0 folder-season auto-split pass), a direct trailing-number match
    /// (`"Title 2"` vs `"Title 2"`) beats a bare-number-to-season match (`"Title 2"` vs `"Title 第二季"`) on equal similarity.
    static func bestMatch(
        for query: ArtworkQuery,
        among candidates: [ArtworkCandidate],
        preferExactNumber: Bool = false
    ) -> (candidate: ArtworkCandidate, comparison: Comparison)? {
        if let composite = query.composite {
            var chosen: (candidate: ArtworkCandidate, quality: CompositeTitleRule.MatchQuality, distance: Int)?
            for candidate in candidates {
                guard candidate.kindMatches else { continue }
                guard let quality = CompositeTitleRule.evaluate(
                    anchorTitles: composite.anchorTitles,
                    anchorYear: composite.anchorYear,
                    unitTitle: composite.unitTitle,
                    candidateNames: candidate.names,
                    candidateYear: candidate.year
                ) else { continue }
                let distance = query.year.flatMap { y in candidate.year.map { abs(y - $0) } } ?? Int.max
                if let current = chosen {
                    let better = quality > current.quality || (quality == current.quality && distance < current.distance)
                    if better { chosen = (candidate, quality, distance) }
                } else {
                    chosen = (candidate, quality, distance)
                }
            }
            return chosen.map {
                ($0.candidate, Comparison(similarity: $0.quality == .exact ? 1.0 : 0.95, seasonMatches: false, exactNumber: false))
            }
        }
        let asked = query.titles.map(form(of:))
        var chosen: (candidate: ArtworkCandidate, comparison: Comparison, distance: Int)?
        for candidate in candidates {
            let series = candidate.isSeries ?? (query.kind == .series || query.kind == .anime)
            guard candidate.kindMatches, yearAgrees(query.year, candidate.year, series: series) else { continue }
            guard let result = bestComparison(asked, names: candidate.names.map(form(of:)), preferExactNumber: preferExactNumber) else { continue }
            let distance = query.year.flatMap { year in candidate.year.map { abs(year - $0) } } ?? Int.max
            if let current = chosen {
                let better: Bool
                if abs(result.similarity - current.comparison.similarity) > 1e-9 { better = result.similarity > current.comparison.similarity }
                else if preferExactNumber, result.exactNumber != current.comparison.exactNumber { better = result.exactNumber }
                else if result.seasonMatches != current.comparison.seasonMatches { better = result.seasonMatches }
                else { better = distance < current.distance }
                if better { chosen = (candidate, result, distance) }
            } else {
                chosen = (candidate, result, distance)
            }
        }
        return chosen.map { ($0.candidate, $0.comparison) }
    }

    /// The accepted candidate with the highest similarity, or nil.
    /// When `query.composite` is set, enforces the strict D2.4 composite acceptance rule instead of similarity ratios (D3.5).
    static func best(
        for query: ArtworkQuery,
        among candidates: [ArtworkCandidate],
        preferExactNumber: Bool = false
    ) -> (candidate: ArtworkCandidate, similarity: Double)? {
        bestMatch(for: query, among: candidates, preferExactNumber: preferExactNumber).map { ($0.candidate, $0.comparison.similarity) }
    }
}

extension ArtworkQuery {
    /// The titles to ask a service about, in order: the title, then the alternate title when it is a different title.
    var titles: [String] {
        var list = [title]
        if let alternateTitle, !alternateTitle.isEmpty,
           ArtworkTitleMatcher.normalize(alternateTitle) != ArtworkTitleMatcher.normalize(title),
           !ArtworkTitleMatcher.normalize(alternateTitle).isEmpty { list.append(alternateTitle) }
        return list
    }
}
