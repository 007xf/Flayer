import Foundation

/// What a file or folder name says about the title, as far as the name alone can tell.
public enum MediaTitleKind: String, Sendable, Equatable {
    case movie, episode, special, extra, seriesFolder, homeVideo, recording, unknown
}

/// The coarse guess a metadata lookup starts from.
public enum MediaKindGuess: String, Sendable, Equatable {
    case film, series, anime, unknown
}

/// Result of `MediaTitleParser`. Everything is derived from the name (and up to four parent folder names);
/// nothing is looked up. `season` / `episode` are nil when the name does not say; the consumer decides what
/// a missing season means (rule R6). `episodeEnd` / `seasonEnd` are set for ranges (rule R7).
public struct ParsedMediaTitle: Equatable, Sendable {
    public var title: String = ""
    /// Second title of a dual-title name ("中文名 / English Name", "A AKA B"), or a cross-script leaf title inside a season folder.
    public var alternateTitle: String?
    public var year: Int?
    /// A trailing number that looks like a year but is kept in the title (low confidence).
    public var yearCandidate: Int?
    /// Enclosing series folder's cleaned title when a weak leaf sits inside a weak unit or named subfolder under a series root.
    public var enclosingSeriesTitle: String?
    /// Enclosing series folder's release year when known (used only as a plausibility floor: candidate year >= enclosingSeriesYear - 1).
    public var enclosingSeriesYear: Int?
    /// Cleaned unit/subfolder name when a composite title (`"<enclosing> <subfolder>"`) was formed from a subfolder.
    public var subfolderTitle: String?
    public var season: Int?
    /// True when `season` came from a folder label (`第二季`, `Season 2`, `晴空物语 第二季`) rather than an
    /// explicit season marker in the file name (`S02E01`, `S2`, `第2季`). Always false for season 0 / specials.
    public var seasonFromFolder = false
    public var seasonEnd: Int?
    public var episode: Int?
    public var episodeEnd: Int?
    /// Canonical decimal episode label ("8.5", "17.5", "8.75", "0.5"); `episode` stays nil for fractional episodes.
    public var fractionalEpisode: String?
    /// Normalized special category tag extracted from the file name ("OVA", "OAD", "SP", "总集篇", "特别篇", "番外", "特典").
    public var specialTag: String?
    /// `YYYY-MM-DD` for daily shows.
    public var airDate: String?
    public var part: Int?
    /// Leading list ordinal from a quoted-title file name (`01｜“晴空物语”.mkv`), used only for ordering
    /// files that have no episode number; cleared when folder context promotes the ordinal to `episode`.
    public var listOrdinal: Int?
    public var edition: String?
    public var episodeTitle: String?
    /// "全12集": how many episodes a pack folder says it holds.
    public var episodeCount: Int?
    public var kind: MediaTitleKind = .unknown
    /// An episode number from anime style numbering ("Title - 142") with no season: needs an online mapping.
    public var isAbsoluteEpisode = false
    /// "剧场版": a film that belongs to a series.
    public var isSeriesMovie = false
    /// The name starts with a fansub style release group in brackets.
    public var hasReleaseGroup = false
    /// Explicit provider ids from the name: keys `tmdb`, `imdb`, `tvdb`, `bangumi`.
    public var providerIDs: [String: String] = [:]
    /// `YYYY-MM-DD` read from a camera or screen recording name.
    public var recordedDate: String?
    var animeHint = false
    var animeNumbered = false

    public var kindGuess: MediaKindGuess {
        switch kind {
        case .episode, .special, .seriesFolder: return animeHint ? .anime : .series
        case .movie: return isSeriesMovie && animeHint ? .anime : .film
        case .extra: return animeHint ? .anime : .unknown
        case .homeVideo, .recording, .unknown: return .unknown
        }
    }

    /// The key that groups episodes of one series (or identifies one film): the normalised title plus the
    /// year when there is one. Empty when the name gave no title.
    public var titleKey: String { MediaTitleParser.titleKey(title: title, year: year) }

    public init() {}
}

/// An original, pure parser for video file names and the folders around them. It reads one name (and
/// optionally the names of up to four parent folders) and returns a cleaned title with year, season,
/// episode and a kind guess. No I/O, no network.
///
/// Rules (see the table test `MediaTitleParserTests`):
/// - R1 a year is taken when parenthesised or bracketed, or when it follows the title and is followed by a
///   technical tag; a bare year that is the last thing in a dot separated name is a year too (scene style).
///   A bare trailing number in a space separated name stays in the title and is kept as `yearCandidate`.
/// - A year candidate later than `maxYear` (by default the current year plus one) is never a year, in any rule.
/// - R2 a name made only of digits is a title, except that 1 to 4 ASCII digits inside a recognised series or season
///   folder (excluding plausible years 1900...maxYear) is an episode number; five or more digits and plausible years
///   stay text. R3 a title-initial number is never the year, except `(YYYY) Title`, `[YYYY] Title` and `YYYY - Title`.
/// - R4 noise tags are removed only after the title has started. R5 "Episode" / "Season" without a number
///   is not a marker. R6 episode without season leaves the season nil. R7 multi-episode names give the
///   first and last number.
public enum MediaTitleParser {
    // MARK: Public entry points

    /// Maximum number of ancestor folders inspected above a file or folder.
    public static let maximumParentDepth = 4

    /// `path` is a filesystem path or a relative media path. A trailing slash denotes a folder.
    public static func parse(path: String, maxYear: Int = defaultMaxYear()) -> ParsedMediaTitle {
        parse(path: path, localAbsolute: path.hasPrefix("/"), maxYear: maxYear)
    }

    private static func parse(path: String, localAbsolute: Bool, maxYear: Int) -> ParsedMediaTitle {
        let parts = path.split(separator: "/")
        guard let leaf = parts.last else { return ParsedMediaTitle() }
        return parse(name: String(leaf), isFolder: path.hasSuffix("/"), parentComponents: parts.dropLast(),
                     localAbsolute: localAbsolute, maxYear: maxYear)
    }

    /// A remote URL's leading slash anchors it at the server, not at the Mac's filesystem root.
    public static func parse(url: URL, maxYear: Int = defaultMaxYear()) -> ParsedMediaTitle {
        guard url.isFileURL else { return parse(path: url.path, localAbsolute: false, maxYear: maxYear) }
        let parts = url.standardizedFileURL.pathComponents.filter { $0 != "/" }
        guard let leaf = parts.last else { return ParsedMediaTitle() }
        return parse(name: leaf, isFolder: false, parentComponents: parts.dropLast(), localAbsolute: true, maxYear: maxYear)
    }

    /// `parents` contains listing labels, farthest to nearest. Only an explicit "/" marks filesystem components.
    public static func parse(name: String, isFolder: Bool = false, parents: [String] = [], maxYear: Int = defaultMaxYear()) -> ParsedMediaTitle {
        parse(name: name, isFolder: isFolder, parentComponents: parents[...],
              localAbsolute: parents.first == "/", maxYear: maxYear)
    }

    /// Remove only a *known* account or mount prefix before applying the depth limit. A folder called
    /// Users/Volumes anywhere else is an ordinary stop container and must not also discard its child.
    private static func videoParents<S: StringProtocol>(_ parents: ArraySlice<S>, localAbsolute: Bool) -> [String] {
        var content = parents
        if localAbsolute {
            if let first = content.first, first == "/" { content = content.dropFirst() }
            var root = content
            if root.first?.lowercased() == "system", root.dropFirst().first?.lowercased() == "volumes",
               root.dropFirst(2).first?.lowercased() == "data" {
                root = root.dropFirst(3) // macOS data-volume spelling of the same home/mount roots
            }
            if let first = root.first?.lowercased(), first == "users" || first == "volumes" {
                content = root.dropFirst(2)
            }
        }
        return content.suffix(maximumParentDepth).map { String($0) }
    }

    private static func parse<S: StringProtocol>(name: String, isFolder: Bool, parentComponents: ArraySlice<S>,
                                                 localAbsolute: Bool, maxYear: Int) -> ParsedMediaTitle {
        if !isFolder, isAudioFileName(name) {
            // Audio's frozen two-label context predates the video root and folder rules.
            return MediaTitleParserAudio061.parse(name: name, isFolder: false,
                                                  parents: parentComponents.suffix(2).map { String($0) }, maxYear: maxYear)
        }
        return parseVideo(name: name, isFolder: isFolder,
                          effectiveParents: videoParents(parentComponents, localAbsolute: localAbsolute), maxYear: maxYear)
    }

    private static func parseVideo(name: String, isFolder: Bool, effectiveParents: [String], maxYear: Int) -> ParsedMediaTitle {
        let parentHasSeriesOrSeason: Bool = {
            guard !isFolder else { return false }
            for rawFolder in effectiveParents.reversed() {
                let folder = trimFolderName(rawFolder)
                if folder.isEmpty || folder == "/" { return false }
                if SeriesFilmRules.isFilmsFolderName(folder) { return false }
                if isSeriesOrSeasonFolder(folder, maxYear: maxYear) { return true }
                if SeriesFilmRules.isAncillarySeriesSubfolderName(folder) { return false }
                if SeriesFilmRules.isStopContainerFolderName(folder) { return false }
                if weakUnitFolderLabel(folder) != nil { return false }
                if isQualityOrReleaseOnlyFolder(folder, maxYear: maxYear) { continue }
                return false
            }
            return false
        }()
        var result: ParsedMediaTitle
        var quotedContext: QuotedOrdinalContext?
        if !isFolder, parentHasSeriesOrSeason, let bareEpisode = bareNumericEpisode(from: name, maxYear: maxYear) {
            result = ParsedMediaTitle()
            result.episode = bareEpisode
        } else if !isFolder, parentHasSeriesOrSeason, let bareFraction = bareFractionalEpisode(from: name) {
            result = ParsedMediaTitle()
            result.season = 0
            result.fractionalEpisode = bareFraction
            result.kind = .special
        } else {
            let parsed = parseLeafWithContext(name, isFolder: isFolder, parentHasSeason: parentHasSeriesOrSeason, maxYear: maxYear)
            result = parsed.result
            quotedContext = parsed.quotedContext
            // A hash-like or generic stem ("a1b2c3d4e5f6", "video") says nothing; the caller shows the raw name.
            if !isFolder, result.kind == .unknown, !result.title.isEmpty, isUnusableStem(result.title) {
                result.title = ""
                result.alternateTitle = nil
                quotedContext?.unsplitTitle = ""
            }
        }
        applyContext(to: &result, quotedContext: quotedContext, leafName: name, isFolder: isFolder, parents: effectiveParents, maxYear: maxYear)
        finalizeKind(&result, isFolder: isFolder)
        return result
    }

    private static let audioFileExtensions: Set<String> = [
        "mp3", "flac", "m4a", "aac", "wav", "ogg", "opus", "ape", "wv", "alac"
    ]

    /// True when `rawName` carries a known audio extension; audio files never inherit a folder title (S8).
    public static func isAudioFileName(_ rawName: String) -> Bool {
        guard let dot = rawName.lastIndex(of: ".") else { return false }
        let ext = rawName[rawName.index(after: dot)...].lowercased()
        return audioFileExtensions.contains(ext)
    }

    /// Single source of truth for a subfolder unit's cleaned unit title, composite title, and composite key (D1.1, S1, A1).
    public struct UnitCompositeIdentity: Equatable, Sendable {
        public let unitTitle: String
        public let compositeTitle: String
        public let compositeKey: String
        public let isWeakUnit: Bool
        public let roleWord: UnitRoleWord?
        public let subfolderYear: Int?
        public let isComposite: Bool
    }

    /// Computes a unit subfolder's cleaned name, composite title, and composite key using the exact same rules
    /// across `MediaTitleParser`, `TitleDetailFolderDiscoverer`, Home, and Drive Browser (S1, A1).
    public static func unitCompositeIdentity(
        enclosingTitle: String,
        enclosingYear: Int?,
        subfolderName: String,
        maxYear: Int = defaultMaxYear()
    ) -> UnitCompositeIdentity? {
        let trimmedAnchor = enclosingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSub = trimFolderName(subfolderName)
        guard !trimmedSub.isEmpty else { return nil }

        if let weak = weakUnitFolderLabel(trimmedSub) {
            let compositeTitle = trimmedAnchor.isEmpty ? weak : "\(trimmedAnchor) \(weak)"
            let compositeKey = titleKey(title: compositeTitle, year: nil)
            return UnitCompositeIdentity(
                unitTitle: weak,
                compositeTitle: compositeTitle,
                compositeKey: compositeKey,
                isWeakUnit: true,
                roleWord: nil,
                subfolderYear: nil,
                isComposite: !trimmedAnchor.isEmpty
            )
        }

        if let role = UnitRoleWord.classify(trimmedSub) {
            let compositeTitle = trimmedAnchor.isEmpty ? trimmedSub : "\(trimmedAnchor) \(trimmedSub)"
            let compositeKey = titleKey(title: compositeTitle, year: nil)
            return UnitCompositeIdentity(
                unitTitle: trimmedSub,
                compositeTitle: compositeTitle,
                compositeKey: compositeKey,
                isWeakUnit: false,
                roleWord: role,
                subfolderYear: nil,
                isComposite: !trimmedAnchor.isEmpty
            )
        }

        let parsedSub = parseLeaf(trimmedSub, isFolder: true, maxYear: maxYear)
        let subTitle = parsedSub.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !subTitle.isEmpty else { return nil }

        if let subYear = parsedSub.year {
            return UnitCompositeIdentity(
                unitTitle: subTitle,
                compositeTitle: subTitle,
                compositeKey: titleKey(title: subTitle, year: subYear),
                isWeakUnit: false,
                roleWord: nil,
                subfolderYear: subYear,
                isComposite: false
            )
        }

        if enclosingYear != nil, !trimmedAnchor.isEmpty {
            let anchorKey = titleKey(title: trimmedAnchor, year: nil)
            let subKey = titleKey(title: subTitle, year: nil)
            let compositeTitle = (!anchorKey.isEmpty && subKey.hasPrefix(anchorKey))
                ? subTitle
                : "\(trimmedAnchor) \(subTitle)"
            return UnitCompositeIdentity(
                unitTitle: subTitle,
                compositeTitle: compositeTitle,
                compositeKey: titleKey(title: compositeTitle, year: nil),
                isWeakUnit: false,
                roleWord: nil,
                subfolderYear: nil,
                isComposite: true
            )
        }

        return UnitCompositeIdentity(
            unitTitle: subTitle,
            compositeTitle: subTitle,
            compositeKey: titleKey(title: subTitle, year: nil),
            isWeakUnit: false,
            roleWord: nil,
            subfolderYear: nil,
            isComposite: false
        )
    }

    /// Collapses whitespace runs (ASCII and ideographic), trims ends, and folds full-width characters for natural sorting.
    public static func collapsedWidthFoldedName(_ raw: String) -> String {
        let folded = raw.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3000}", with: " ")  // l10n-ignore: ideographic space normalization, never shown
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Trims ASCII and ideographic spaces (`\u{3000}`) from a folder name.
    static func trimFolderName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{3000}", with: " ")  // l10n-ignore: ideographic space normalization, never shown
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Trims ASCII/ideographic whitespace and folds full-width forms for folder classification rules (` 0` -> `0`).
    static func trimAndFoldFolderName(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3000}", with: " ")  // l10n-ignore: ideographic space normalization, never shown
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Weak unit folder label when a trimmed, width-folded folder name is `0`–`99`, full-width digits,
    /// ASCII Roman numeral `II`–`XII`, or Unicode Roman numeral `Ⅱ`–`Ⅻ` (`ⅱ`–`ⅻ`).
    public static func weakUnitFolderLabel(_ rawName: String) -> String? {
        let trimmedRaw = trimFolderName(rawName)
        if trimmedRaw.count == 1, let mapped = unicodeRomanNumeralLabels[trimmedRaw] {
            return mapped
        }
        let folded = trimAndFoldFolderName(rawName)
        guard !folded.isEmpty else { return nil }
        if (1...2).contains(folded.count), folded.allSatisfy({ $0.isASCII && $0.isNumber }),
           let val = Int(folded), (0...99).contains(val) {
            return folded == "00" ? "00" : String(val)
        }
        let upper = folded.uppercased()
        if weakUnitRomanNumerals.contains(upper) {
            return upper
        }
        return nil
    }

    /// Numeric value for a weak unit folder (`0`–`99` or Roman `II`–`XII` / `Ⅱ`–`Ⅻ` -> `2`–`12`), or nil.
    public static func weakUnitNumericValue(_ rawName: String) -> Int? {
        guard let label = weakUnitFolderLabel(rawName) else { return nil }
        if let n = Int(label) { return n }
        return weakUnitRomanValues[label]
    }

    /// Roman numeral string for `2...12` (`II`...`XII`), or nil outside that range.
    public static func romanNumeral(for number: Int) -> String? {
        weakUnitRomanByValue[number]
    }

    private static let unicodeRomanNumeralLabels: [String: String] = [
        "\u{2161}": "II", "\u{2162}": "III", "\u{2163}": "IV", "\u{2164}": "V",
        "\u{2165}": "VI", "\u{2166}": "VII", "\u{2167}": "VIII", "\u{2168}": "IX",
        "\u{2169}": "X", "\u{216A}": "XI", "\u{216B}": "XII",
        "\u{2171}": "II", "\u{2172}": "III", "\u{2173}": "IV", "\u{2174}": "V",
        "\u{2175}": "VI", "\u{2176}": "VII", "\u{2177}": "VIII", "\u{2178}": "IX",
        "\u{2179}": "X", "\u{217A}": "XI", "\u{217B}": "XII"
    ]

    private static let weakUnitRomanNumerals: Set<String> = [
        "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X", "XI", "XII"
    ]

    private static let weakUnitRomanValues: [String: Int] = [
        "II": 2, "III": 3, "IV": 4, "V": 5, "VI": 6, "VII": 7,
        "VIII": 8, "IX": 9, "X": 10, "XI": 11, "XII": 12
    ]

    private static let weakUnitRomanByValue: [Int: String] = [
        2: "II", 3: "III", 4: "IV", 5: "V", 6: "VI", 7: "VII",
        8: "VIII", 9: "IX", 10: "X", 11: "XI", 12: "XII"
    ]

    /// True when a folder carries only quality, disc, or release-group tags and no title (`2160p`, `[HEVC 2160p FLAC]`, `BDMV`, `Disc 1`).
    public static func isQualityOrReleaseOnlyFolder(_ rawName: String, maxYear: Int = defaultMaxYear()) -> Bool {
        let folded = trimAndFoldFolderName(rawName)
        guard !folded.isEmpty, folded != "/" else { return false }
        if seasonNumber(ofFolderName: folded, maxYear: maxYear) != nil { return false }
        if SeriesFilmRules.isFilmsFolderName(folded) || SeriesFilmRules.isAncillarySeriesSubfolderName(folded) { return false }
        if SeriesFilmRules.isStopContainerFolderName(folded) { return false }
        if weakUnitFolderLabel(folded) != nil { return false }

        let text = normalise(folded)
        let tokens = tokenise(text)
        guard !tokens.isEmpty else { return true }
        let plain = tokens.filter { $0.bracket == nil }
        if plain.isEmpty {
            // Entire folder name is wrapped in brackets: transparent if all tokens are technical tags,
            // or a single ASCII release-group tag without spaces/CJK (e.g. `[VCB-Studio]`).
            var groups: [[Token]] = []
            for tok in tokens {
                if let last = groups.last?.last, last.group == tok.group {
                    groups[groups.count - 1].append(tok)
                } else {
                    groups.append([tok])
                }
            }
            for grp in groups {
                let words = grp.map(\.text)
                if words.allSatisfy({ isBracketTechnicalWord($0, maxYear: maxYear) }) { continue }
                if grp.count == 1, grp[0].bracket == "[",
                   !containsCJK(words[0]),
                   bareYear(words[0], maxYear: maxYear) == nil,
                   words[0].allSatisfy({ $0.isASCII }) {
                    continue
                }
                return false
            }
            return true
        }

        // Check whether every unbracketed token is a technical/quality/disc tag.
        var i = 0
        while i < plain.count {
            let word = plain[i].text
            let lower = word.lowercased()
            if word.allSatisfy({ "-/+&|._:".contains($0) }) { i += 1; continue }
            if isBracketTechnicalWord(word, maxYear: maxYear) || qualityFolderExtraWords.contains(lower) {
                i += 1; continue
            }
            if partGluedRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil
                || discGluedRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
                i += 1; continue
            }
            if ["disc", "disk", "cd", "dvd", "bd", "vol", "volume", "part", "pt"].contains(lower) {
                if i + 1 < plain.count, matchesRegex(oneOrTwoDigitsRegex, in: plain[i + 1].text) {
                    i += 2; continue
                }
                i += 1; continue
            }
            return false
        }
        return true
    }

    private static let qualityFolderExtraWords: Set<String> = [
        "stream", "video_ts", "audio_ts", "certificate", "raws", "rips", "encode", "encodes",
        "bdbox", "bd-box", "box", "dvdbox", "remuxes", "1080p", "2160p", "720p", "4k", "8k"
    ]
    private static let discGluedRegex = rx(#"^(?:bd|dvd|vol|volume|d)\d{1,2}$"#)

    private static func stripMediaExtension(_ rawName: String) -> String {
        var name = String(rawName.prefix(512))
        if let dot = name.lastIndex(of: "."), name[name.index(after: dot)...].count <= 5,
           mediaExtensions.contains(name[name.index(after: dot)...].lowercased()) {
            name = String(name[..<dot])
        }
        return name
    }

    private static func isSeriesOrSeasonFolder(_ folderName: String, maxYear: Int) -> Bool {
        let trimmed = trimFolderName(folderName)
        guard !trimmed.isEmpty else { return false }
        if SeriesFilmRules.isFilmsFolderName(trimmed) { return false }
        if seasonNumber(ofFolderName: trimmed, maxYear: maxYear) != nil { return true }
        let parsed = parseLeaf(trimmed, isFolder: true, maxYear: maxYear)
        return parsed.season != nil || parsed.kind == .seriesFolder || parsed.episodeCount != nil
    }

    /// A file whose stem (without media extension) is 1 to 4 ASCII digits (excluding plausible years
    /// 1900...maxYear and zero) is an episode number when placed inside a recognised series or season folder.
    private static func bareNumericEpisode(from rawName: String, maxYear: Int) -> Int? {
        let stem = stripMediaExtension(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4).contains(stem.count),
              stem.allSatisfy({ $0.isASCII && $0.isNumber }),
              bareYear(stem, maxYear: maxYear) == nil,
              let value = Int(stem), value > 0 else { return nil }
        return value
    }

    /// Canonical decimal episode label: strips leading zeros on the whole part and trailing zeros on the fractional
    /// part, rejecting `.0` and `.0x` forms, and allowing two-digit fractions only for `.25` and `.75` (single-digit
    /// fractions `.1`–`.9` are allowed).
    static func canonicalFractionalEpisode(whole: String, fraction: String) -> String? {
        guard (1...3).contains(whole.count), whole.allSatisfy({ $0.isASCII && $0.isNumber }),
              (1...2).contains(fraction.count), fraction.allSatisfy({ $0.isASCII && $0.isNumber }),
              let firstFrac = fraction.first, firstFrac >= "1", firstFrac <= "9" else { return nil }
        let trimmedWhole = whole.drop(while: { $0 == "0" })
        let normalizedWhole = trimmedWhole.isEmpty ? "0" : String(trimmedWhole)
        var normalizedFraction = fraction
        while normalizedFraction.last == "0" { normalizedFraction.removeLast() }
        guard !normalizedFraction.isEmpty else { return nil }
        if normalizedFraction.count == 2, normalizedFraction != "25", normalizedFraction != "75" {
            return nil
        }
        return "\(normalizedWhole).\(normalizedFraction)"
    }

    private static func bareFractionalEpisode(from rawName: String) -> String? {
        let stem = stripMediaExtension(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let canonical = fractionalEpisodeToken(stem), canonical.hasSuffix(".5") else { return nil }
        return canonical
    }

    private static func isHalfOrQuarterFraction(_ canonical: String) -> Bool {
        canonical.hasSuffix(".5") || canonical.hasSuffix(".25") || canonical.hasSuffix(".75")
    }

    private static func tokensHaveSeriesContext(_ tokens: [Token]) -> Bool {
        for (i, token) in tokens.enumerated() {
            let text = token.text
            let lower = text.lowercased()
            if mayStartSeasonToken(lower) {
                if matchesRegex(seasonEpisodeRegex, in: text)
                    || (text.utf8.contains(0x2E) && matchesRegex(seasonFractionalEpisodeRegex, in: text))
                    || matchesRegex(seasonOnlyRegex, in: lower)
                    || (lower.utf8.contains(0x2D) && matchesRegex(seasonRangeRegex, in: lower)) {
                    return true
                }
            } else if mayStartEpisodeToken(lower) {
                if matchesRegex(episodeOnlyRegex, in: text)
                    || (text.utf8.contains(0x2E) && matchesRegex(episodeFractionalOnlyRegex, in: text)) {
                    return true
                }
            } else if text.utf8.first == 0xE7, text.hasPrefix("第") {  // l10n-ignore: file name vocabulary, matched against names, never shown
                if matchesRegex(chineseSeasonRegex, in: text)
                    || matchesRegex(chineseEpisodeRegex, in: text)
                    || (text.utf8.contains(0x2E) && matchesRegex(chineseFractionalEpisodeRegex, in: text)) {
                    return true
                }
            }
            if token.bracket == nil, i + 1 < tokens.count, tokens[i + 1].bracket == nil {
                let nextText = tokens[i + 1].text
                if ["season", "series"].contains(lower),
                   mayContainRegexDigit(nextText),
                   matchesRegex(rangeNumberRegex, in: nextText) {
                    return true
                }
                if ["ep", "e", "episode"].contains(lower),
                   mayContainRegexDigit(nextText),
                   (matchesRegex(rangeNumberRegex, in: nextText) || fractionalEpisodeToken(nextText) != nil) {
                    return true
                }
            }
            if token.bracket == nil, text == "第", i + 2 < tokens.count, tokens[i + 1].bracket == nil, tokens[i + 2].bracket == nil,  // l10n-ignore: file name vocabulary
               tokens[i + 2].text == "季", let season = number(tokens[i + 1].text), (0...99).contains(season) {  // l10n-ignore: file name vocabulary
                return true
            }
        }
        return false
    }

    private static func fractionalEpisodeToken(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = bareFractionalEpisodeRegex.firstMatch(in: text, range: range),
              let whole = group(match, 1, text), let frac = group(match, 2, text) else { return nil }
        return canonicalFractionalEpisode(whole: whole, fraction: frac)
    }

    /// The season a folder name stands for ("Season 02", "S2", "第二季", "第 2 季", "Specials" -> 0), or nil when the
    /// folder is not a bare season folder (a show folder such as "Night Shift S02 Complete" is not).
    public static func seasonNumber(ofFolderName name: String, maxYear: Int = defaultMaxYear()) -> Int? {
        let folded = trimAndFoldFolderName(name)
        guard !folded.isEmpty else { return nil }
        if let role = UnitRoleWord.classify(folded), role != .specials {
            return nil
        }
        if specialsFolderRegex.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) != nil { return 0 }
        let range = NSRange(folded.startIndex..., in: folded)
        if let m = chineseSeasonSpacedRegex.firstMatch(in: folded, range: range),
           let numText = group(m, 1, folded),
           let season = number(numText), (0...99).contains(season) {
            return season
        }
        let parsed = parseLeaf(folded, isFolder: true, maxYear: maxYear)
        guard parsed.title.isEmpty, let season = parsed.season, (0...99).contains(season) else { return nil }
        return season
    }

    /// Returns a positive season number (`>= 1`) implied by a special's filename prefix (e.g. `【S01】【SP 1】`)
    /// or nearest parent folder (`S01/`, `Season 2/`), or `nil` when none is present (e.g. `Specials/01.mkv`, `S00E01.mkv`).
    static func specialOriginSeason(of url: URL) -> Int? {
        let parts = url.isFileURL
            ? url.standardizedFileURL.pathComponents.filter { $0 != "/" }
            : url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let leaf = parts.last else { return nil }
        let text = normalise(stripMediaExtension(leaf))
        let tokens = tokenise(text)
        if let first = tokens.first, first.bracket == "[" {
            let firstGroup = Array(tokens.prefix { $0.group == first.group })
            if let parsedSeason = parseBracketSeasonGroup(firstGroup), parsedSeason.season > 0 {
                return parsedSeason.season
            }
            if firstGroup.count == 1 {
                let tokenText = firstGroup[0].text
                let range = NSRange(tokenText.startIndex..., in: tokenText)
                if let match = seasonFractionalEpisodeRegex.firstMatch(in: tokenText, range: range),
                   let s = group(match, 1, tokenText).flatMap(Int.init), s > 0 {
                    return s
                }
            }
        }
        for token in tokens where token.bracket == nil {
            let range = NSRange(token.text.startIndex..., in: token.text)
            if let match = seasonFractionalEpisodeRegex.firstMatch(in: token.text, range: range),
               let s = group(match, 1, token.text).flatMap(Int.init), s > 0 {
                return s
            }
            if let match = seasonEpisodeRegex.firstMatch(in: token.text, range: range),
               let s = group(match, 1, token.text).flatMap(Int.init), s > 0 {
                return s
            }
            let lower = token.text.lowercased()
            if let match = seasonOnlyRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let s = group(match, 1, lower).flatMap(Int.init), s > 0 {
                return s
            }
        }
        let parents = videoParents(parts.dropLast(), localAbsolute: url.isFileURL)
        for folder in parents.reversed() {
            if let folderSeason = seasonNumber(ofFolderName: folder) {
                return folderSeason > 0 ? folderSeason : nil
            }
            if !isQualityOrReleaseOnlyFolder(folder) { break }
        }
        return nil
    }

    /// Normalised grouping key: Unicode compatibility folded, case and diacritics folded, everything but
    /// letters and digits removed. `"Night Shift", 2015` gives `nightshift|2015`.
    public static func titleKey(title: String, year: Int?) -> String {
        let folded = title.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var key = ""
        for scalar in folded.unicodeScalars where CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
            key.unicodeScalars.append(scalar)
        }
        guard !key.isEmpty else { return "" }
        if let year { key += "|\(year)" }
        return key
    }

    // MARK: Leaf parsing

    private struct Token {
        var text: String
        var bracket: Character?
        var group: Int
        var dotBefore: Bool
    }

    private struct Marker {
        var consumed: Int
        /// Only meaningful after the title has ended (a word such as "Complete" can be part of a title).
        var tailOnly = false
        /// An episode style marker: words that follow it can be the episode title.
        var episodic = false
        var apply: (inout Work) -> Void
    }

    private struct Work {
        var result = ParsedMediaTitle()
        var episodeTitleWords: [String] = []
        var pack = false
        var recap = false
        var sawSeasonZeroMarker = false
        var viaDash = false
    }

    // Suffix removal uses the exact 0.6.1 vocabulary; audio routing above is deliberately separate.
    private static let mediaExtensions = MediaTitleParserAudio061.mediaExtensions

    private struct QuotedOrdinalContext {
        var ordinal: Int
        var unsplitTitle: String
    }

    /// True when a file name matches the leading quoted-list-ordinal shape (`01｜“晴空物语”.mkv`).
    public static func hasQuotedListOrdinal(_ rawName: String) -> Bool {
        guard !isAudioFileName(rawName),
              let extracted = extractQuotedListOrdinal(from: stripMediaExtension(rawName)) else {
            return false
        }
        return parseDeviceName(extracted.cleaned) == nil
    }

    private static let quotedOrdinalPairs: [Character: Character] = [
        "\u{201C}": "\u{201D}",
        "\"": "\"",
        "\u{2018}": "\u{2019}",
        "\u{300C}": "\u{300D}",  // l10n-ignore: file name vocabulary
        "\u{300E}": "\u{300F}",  // l10n-ignore: file name vocabulary
        "\u{300A}": "\u{300B}",  // l10n-ignore: file name vocabulary
    ]

    private static let nonCornerQuotedPairs: [(Character, Character)] = [
        ("\u{201C}", "\u{201D}"),
        ("\"", "\""),
        ("\u{2018}", "\u{2019}"),
        ("\u{300A}", "\u{300B}"),  // l10n-ignore: file name vocabulary
    ]

    private static let cornerBracketPairs: [(Character, Character)] = [
        ("\u{300C}", "\u{300D}"),  // l10n-ignore: file name vocabulary
        ("\u{300E}", "\u{300F}"),  // l10n-ignore: file name vocabulary
    ]

    private static func asciiOrFullWidthDigit(_ ch: Character) -> Int? {
        guard ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value else { return nil }
        if (0x0030...0x0039).contains(v) { return Int(v - 0x0030) }
        if (0xFF10...0xFF19).contains(v) { return Int(v - 0xFF10) }
        return nil
    }

    private static func isIntraWordApostrophe(at idx: Int, in chars: [Character]) -> Bool {
        guard chars[idx] == "\u{2019}", idx > 0, idx + 1 < chars.count else { return false }
        guard isLatinLetter(chars[idx - 1]), isLatinLetter(chars[idx + 1]) else { return false }
        var end = idx + 1
        while end < chars.count, isLatinLetter(chars[end]) { end += 1 }
        // A word-final suffix (`Harbor’s`, `Don’t`, `we’re`); otherwise the mark closes a quote (`‘Sky Tale’Remastered`).
        let suffix = String(chars[(idx + 1)..<end]).lowercased()
        guard apostropheSuffixes.contains(suffix) else { return false }
        return end >= chars.count || !chars[end].isLetter
    }

    private static let apostropheSuffixes: Set<String> = ["s", "t", "re", "ve", "ll", "d", "m"]

    /// A letter of the Latin script (basic Latin, Latin-1 Supplement and Latin Extended-A/B letters).
    private static func isLatinLetter(_ ch: Character) -> Bool {
        guard ch.isLetter, let v = ch.unicodeScalars.first?.value else { return false }
        return (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || ((0xC0...0x24F).contains(v) && v != 0xD7 && v != 0xF7)
    }

    private static func isTechnicalCornerBracketInterior(_ interior: Substring, maxYear: Int) -> Bool {
        guard !interior.contains(where: { "\u{300C}\u{300D}\u{300E}\u{300F}".contains($0) }) else { return false }  // l10n-ignore: file name vocabulary
        let text = normalise(String(interior))
        guard !text.isEmpty, text.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        let pieces = flatSplit(text).map(\.0)
        guard !pieces.isEmpty else { return false }
        for piece in pieces {
            if isBracketTechnicalWord(piece, maxYear: maxYear) { continue }
            let subparts = piece.split(whereSeparator: { "/|&,、".contains($0) }).map(String.init)  // l10n-ignore: file name vocabulary
            guard subparts.count > 1, subparts.allSatisfy({ isBracketTechnicalWord($0, maxYear: maxYear) }) else {
                return false
            }
        }
        return true
    }

    /// Rejects additional quoted phrases in a quoted-ordinal tail, while exempting different-kind
    /// CJK corner-bracket groups (`「…」` / `『…』`) whose interior consists purely of technical/subtitle tags
    /// (rewriting exempted groups to `[…]` so `parseLeaf` treats them as bracketed metadata tags).
    private static func validateAndRewriteQuotedTail(_ tail: String, maxYear: Int) -> String? {
        guard !tail.isEmpty else { return tail }
        for (open, close) in nonCornerQuotedPairs {
            if let openIdx = tail.firstIndex(of: open),
               tail[tail.index(after: openIdx)...].contains(close) {
                return nil
            }
        }
        var current = tail
        for (open, close) in cornerBracketPairs {
            var rewritten = ""
            rewritten.reserveCapacity(current.count)
            var cursor = current.startIndex
            while cursor < current.endIndex {
                guard let openIdx = current[cursor...].firstIndex(of: open) else {
                    rewritten.append(contentsOf: current[cursor...])
                    break
                }
                let afterOpen = current.index(after: openIdx)
                guard let closeIdx = current[afterOpen...].firstIndex(of: close) else {
                    rewritten.append(contentsOf: current[cursor...])
                    break
                }
                let interior = current[afterOpen..<closeIdx]
                guard isTechnicalCornerBracketInterior(interior, maxYear: maxYear) else {
                    return nil
                }
                rewritten.append(contentsOf: current[cursor..<openIdx])
                rewritten.append("[")
                rewritten.append(contentsOf: interior)
                rewritten.append("]")
                cursor = current.index(after: closeIdx)
            }
            current = rewritten
        }
        return current
    }

    /// Parses a leading `NN｜“Title”` (1–3 ASCII/full-width positive digits + `|`/`｜` + one required quote pair)
    /// from a file stem, removing only the ordinal prefix, bar, and that single pair of quotes.
    static func extractQuotedListOrdinal(from stem: String, maxYear: Int = defaultMaxYear()) -> (ordinal: Int, inner: String, cleaned: String)? {
        let chars = Array(stem)
        var i = 0
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        let digitStart = i
        var ordinal = 0
        while i < chars.count, let digit = asciiOrFullWidthDigit(chars[i]) {
            ordinal = ordinal * 10 + digit
            i += 1
            if i - digitStart > 3 { return nil }
        }
        let digitCount = i - digitStart
        guard (1...3).contains(digitCount), ordinal > 0 else { return nil }

        while i < chars.count, chars[i].isWhitespace { i += 1 }
        guard i < chars.count, chars[i] == "|" || chars[i] == "\u{FF5C}" else { return nil }  // l10n-ignore: file name vocabulary
        i += 1
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        guard i < chars.count, let closeQuote = quotedOrdinalPairs[chars[i]] else { return nil }
        let openQuote = chars[i]
        let innerStart = i + 1
        guard innerStart < chars.count,
              let closeIndex = (innerStart..<chars.count).first(where: { idx in
                  guard chars[idx] == closeQuote else { return false }
                  if openQuote == "\u{2018}", isIntraWordApostrophe(at: idx, in: chars) {
                      return false
                  }
                  return true
              }) else { return nil }

        let innerSlice = chars[innerStart..<closeIndex]
        // Reject empty/whitespace-only inner text and nested same-kind opening quotes.
        guard !innerSlice.isEmpty, !innerSlice.allSatisfy(\.isWhitespace) else { return nil }
        if openQuote != closeQuote, innerSlice.contains(openQuote) { return nil }

        // Reject extra same-kind quotes or additional quoted pairs in the tail (e.g. `01｜"A" and "B"`),
        // allowing intra-word typographic apostrophes (`Director’s`) when paired with `‘…’`.
        // Same-kind corner brackets in the tail (`「Title」「1080p」`) are judged by `validateAndRewriteQuotedTail`.
        let sameKindCornerTail = openQuote == "\u{300C}" || openQuote == "\u{300E}"  // l10n-ignore: file name vocabulary
        for idx in (closeIndex + 1)..<chars.count {
            let ch = chars[idx]
            if sameKindCornerTail, ch == openQuote || ch == closeQuote { continue }
            if ch == openQuote { return nil }
            if ch == closeQuote {
                if openQuote == "\u{2018}", isIntraWordApostrophe(at: idx, in: chars) {
                    continue
                }
                return nil
            }
        }
        let rawTail = String(chars[(closeIndex + 1)...])
        guard let tail = validateAndRewriteQuotedTail(rawTail, maxYear: maxYear) else { return nil }
        // A same-kind bracket that was not part of a technical tag (stray or unmatched) keeps the name rejected.
        if sameKindCornerTail, tail.contains(openQuote) || tail.contains(closeQuote) { return nil }

        let inner = String(innerSlice)
        if tail.isEmpty {
            return (ordinal, inner, inner)
        }
        let cleaned = tail.first?.isWhitespace == true ? "\(inner)\(tail)" : "\(inner) \(tail)"
        return (ordinal, inner, cleaned)
    }

    private struct LeadingChineseEpisodeSeasonMatch {
        var titleTokens: [Token]
        var year: Int?
        var season: Int
        var episode: Int
        var remainderStartIndex: Int
        var detachedRemainderToken: Token?
        var hasReleaseGroup = false
    }

    private static func parseRepeatedEpisodeToken(
        _ token: Token,
        expectedEpisode: Int,
        nextToken: Token?
    ) -> (matched: Bool, detachedToken: Token?) {
        guard token.bracket == nil else { return (false, nil) }
        let text = token.text
        if (1...4).contains(text.count),
           text.allSatisfy({ $0.isASCII && $0.isNumber }),
           let repeated = Int(text),
           repeated == expectedEpisode {
            return (true, nil)
        }
        // Attached subtitle or tag after repeated episode number (`01-开端`, `01:开端`, `01：开端`, `01—开端`, `01-1080p`).
        let chars = Array(text)
        var i = 0
        while i < chars.count, chars[i].isASCII && chars[i].isNumber {
            i += 1
            if i > 4 { return (false, nil) }
        }
        guard (1...4).contains(i), i < chars.count,
              let repeated = Int(String(chars[..<i])),
              repeated == expectedEpisode else {
            return (false, nil)
        }
        let sep = chars[i]
        guard sep == "-" || sep == ":" || sep == "：" || sep == "\u{E000}" else { return (false, nil) }  // l10n-ignore: file name vocabulary
        let remainder = String(chars[(i + 1)...])
        if remainder.isEmpty {
            // `normalise` turns `01：Harbor` into `01: Harbor` (trailing colon on the episode token).
            if sep == ":", let nextToken, nextToken.bracket == nil {
                if noiseLevel(nextToken.text) != .none {
                    return (true, nil)
                }
                let nextRange = NSRange(nextToken.text.startIndex..., in: nextToken.text)
                if let first = nextToken.text.first, !(first.isASCII && first.isNumber),
                   episodeOnlyRegex.firstMatch(in: nextToken.text, range: nextRange) == nil,
                   episodeFractionalOnlyRegex.firstMatch(in: nextToken.text, range: nextRange) == nil {
                    return (true, nil)
                }
            }
            return (false, nil)
        }
        if noiseLevel(remainder) == .none {
            // Reject episode ranges (`01-02`, `01-2`, `01-E02`) while allowing technical tags like `01-1080p`.
            if let first = remainder.first, first.isASCII && first.isNumber {
                return (false, nil)
            }
            let remRange = NSRange(remainder.startIndex..., in: remainder)
            if episodeOnlyRegex.firstMatch(in: remainder, range: remRange) != nil
                || episodeFractionalOnlyRegex.firstMatch(in: remainder, range: remRange) != nil {
                return (false, nil)
            }
        }
        return (true, Token(text: remainder, bracket: nil, group: -1, dotBefore: false))
    }

    /// Matches the `第NN集 Title 第N季 NN [Subtitle]` shape ONLY when all required parts are present:
    /// a leading single-episode `第NN集` token, non-empty title tokens, a later `第N季` token (Chinese or Arabic),
    /// and the same episode number `NN` repeated immediately after `第N季`.
    private static func matchLeadingChineseEpisodeSeason(
        _ tokens: [Token],
        isFolder: Bool,
        hasGroup: Bool,
        hasSeriesContext: Bool,
        maxYear: Int
    ) -> LeadingChineseEpisodeSeasonMatch? {
        guard !isFolder, tokens.count >= 4 else { return nil }
        let first = tokens[0]
        guard first.bracket == nil else { return nil }
        let firstRange = NSRange(first.text.startIndex..., in: first.text)
        guard let epMatch = chineseEpisodeRegex.firstMatch(in: first.text, range: firstRange),
              group(epMatch, 2, first.text) == nil,
              let leadingEpisode = group(epMatch, 1, first.text).flatMap(number) else {
            return nil
        }

        // Find the first unbracketed `第N季` (single token or spaced `第 N 季`) after index 0.
        var seasonIndex: Int?
        var seasonConsumed = 0
        var seasonValue = 0
        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            if tok.bracket == nil {
                let range = NSRange(tok.text.startIndex..., in: tok.text)
                if let m = chineseSeasonRegex.firstMatch(in: tok.text, range: range),
                   let s = group(m, 1, tok.text).flatMap(number), (0...99).contains(s) {
                    seasonIndex = i
                    seasonConsumed = 1
                    seasonValue = s
                    break
                }
                if tok.text == "第", i + 2 < tokens.count,  // l10n-ignore: file name vocabulary
                   tokens[i + 1].bracket == nil, tokens[i + 2].bracket == nil,
                   tokens[i + 2].text == "季",  // l10n-ignore: file name vocabulary
                   let s = number(tokens[i + 1].text), (0...99).contains(s) {
                    seasonIndex = i
                    seasonConsumed = 3
                    seasonValue = s
                    break
                }
            }
            i += 1
        }
        guard let seasonIndex, seasonIndex >= 2 else { return nil }

        let repeatIndex = seasonIndex + seasonConsumed
        guard repeatIndex < tokens.count else { return nil }
        let repeatToken = tokens[repeatIndex]
        let nextAfterRepeat = repeatIndex + 1 < tokens.count ? tokens[repeatIndex + 1] : nil
        let repeatParsed = parseRepeatedEpisodeToken(
            repeatToken,
            expectedEpisode: leadingEpisode,
            nextToken: nextAfterRepeat
        )
        guard repeatParsed.matched else { return nil }

        // Extract title tokens (and an optional year) between `第NN集` and `第N季`,
        // mirroring `parseLeaf`'s exact title-stop rules and rejecting any conflicting non-tailOnly marker.
        let span = Array(tokens[1..<seasonIndex])
        var titleTokens: [Token] = []
        var titleDone = false
        var extractedYear: Int?
        var droppedReleaseGroup = false
        func spanMarkerAt(_ idx: Int) -> Marker? {
            classify(span, idx, titleEmpty: titleTokens.isEmpty, isFolder: false,
                     hasGroup: hasGroup, hasSeriesContext: hasSeriesContext, maxYear: maxYear)
        }
        func spanTagLike(_ idx: Int) -> Bool {
            // `tokens[seasonIndex]` is the `第N季` marker immediately following `span`.
            if idx == span.count { return true }
            guard idx < span.count else { return false }
            return noiseLevel(span[idx].text) != .none || spanMarkerAt(idx) != nil
        }

        var k = 0
        while k < span.count {
            let tok = span[k]
            if !titleDone {
                if titleTokens.isEmpty, tok.bracket != nil {
                    let grp = span[k...].prefix { $0.group == tok.group }
                    if let marker = spanMarkerAt(k), !marker.tailOnly {
                        return nil
                    }
                    let words = grp.map(\.text)
                    if grp.count == 1, let y = bareYear(words[0], maxYear: maxYear) {
                        extractedYear = y
                        k += 1
                        continue
                    }
                    // A `[…]` / `{…}` group before any title word, with more words after it, is a release group
                    // (as the leading group of an ordinary name is), never the title.
                    if tok.bracket == "[" || tok.bracket == "{", k + grp.count < span.count,
                       span[k + grp.count].bracket == nil, titleLike(words) {
                        droppedReleaseGroup = true
                        k += grp.count
                        continue
                    }
                    if titleLike(words), spanMarkerAt(k) == nil {
                        for var item in grp { item.bracket = nil; item.group = -1; titleTokens.append(item) }
                        k += grp.count
                        continue
                    }
                    k += grp.count
                    continue
                }
                if tok.bracket == nil || !titleTokens.isEmpty {
                    var stops = false
                    if tok.bracket != nil {
                        stops = true
                    } else if let marker = spanMarkerAt(k), !marker.tailOnly {
                        return nil
                    } else if bareYearQualifies(span, k, titleTokens: titleTokens, hasYear: extractedYear != nil, maxYear: maxYear, tagLike: spanTagLike) {
                        stops = true
                    } else {
                        switch noiseLevel(tok.text) {
                        case .strong:
                            stops = !(titleTokens.isEmpty && isCJKTag(tok.text))
                        case .weak:
                            stops = !titleTokens.isEmpty && (k + 1 >= span.count || spanTagLike(k + 1))
                        case .ultraWeak:
                            stops = !titleTokens.isEmpty && k + 1 < span.count && noiseLevel(span[k + 1].text) == .strong
                        case .none:
                            stops = false
                        }
                    }
                    if !stops {
                        titleTokens.append(tok)
                        k += 1
                        continue
                    }
                    titleDone = true
                }
            }

            if tok.bracket != nil {
                let grp = span[k...].prefix { $0.group == tok.group }
                if let marker = spanMarkerAt(k), !marker.tailOnly {
                    return nil
                }
                if grp.count == 1, let only = grp.first, extractedYear == nil, let y = bareYear(only.text, maxYear: maxYear) {
                    extractedYear = y
                }
                k += grp.count
                continue
            }
            if let marker = spanMarkerAt(k) {
                if !marker.tailOnly { return nil }
                k += max(1, marker.consumed)
                continue
            }
            if extractedYear == nil, let y = bareYear(tok.text, maxYear: maxYear),
               (tok.dotBefore || spanTagLike(k + 1) || k + 1 >= span.count
                || (k + 1 < span.count && languageTags.contains(span[k + 1].text.lowercased()))) {
                extractedYear = y
                k += 1
                continue
            }
            k += 1
        }
        while let last = titleTokens.last, isDash(last.text) { titleTokens.removeLast() }
        while let firstTitle = titleTokens.first, isDash(firstTitle.text) { titleTokens.removeFirst() }
        guard !titleTokens.isEmpty else { return nil }

        return LeadingChineseEpisodeSeasonMatch(
            titleTokens: titleTokens,
            year: extractedYear,
            season: seasonValue,
            episode: leadingEpisode,
            remainderStartIndex: repeatIndex + 1,
            detachedRemainderToken: repeatParsed.detachedToken,
            hasReleaseGroup: droppedReleaseGroup
        )
    }

    private static func parseLeaf(_ rawName: String, isFolder: Bool, parentHasSeason: Bool = false, maxYear: Int) -> ParsedMediaTitle {
        parseLeafWithContext(rawName, isFolder: isFolder, parentHasSeason: parentHasSeason, maxYear: maxYear).result
    }

    private static func parseLeafWithContext(
        _ rawName: String,
        isFolder: Bool,
        parentHasSeason: Bool = false,
        maxYear: Int
    ) -> (result: ParsedMediaTitle, quotedContext: QuotedOrdinalContext?) {
        // File names are at most 255 bytes; anything longer is not a name worth reading in full.
        var name = String(rawName.prefix(512))
        if isFolder, let role = UnitRoleWord.classify(name), role != .specials {
            var roleResult = ParsedMediaTitle()
            roleResult.title = trimFolderName(name)
            return (roleResult, nil)
        }
        if !isFolder, let dot = name.lastIndex(of: "."), name[name.index(after: dot)...].count <= 5,
           mediaExtensions.contains(name[name.index(after: dot)...].lowercased()) {
            name = String(name[..<dot])
        }
        var quotedListOrdinal: Int?
        if !isFolder, let extracted = extractQuotedListOrdinal(from: name, maxYear: maxYear) {
            quotedListOrdinal = extracted.ordinal
            name = extracted.cleaned
        }
        if let special = parseDeviceName(name) { return (special, nil) }

        var work = Work()
        var text = normalise(name)
        // Broadcast-season tags that fansub names put before the title ("★4月新番").
        if !isAllASCII(text), text.contains("★") || text.contains("☆") || text.contains("月") {  // l10n-ignore: file name vocabulary, matched against names, never shown
            text = seasonTagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }

        // Explicit ids in the name.
        if text.utf8.contains(where: { $0 == 0x5B || $0 == 0x7B || $0 == 0x28 }) {
            for match in idRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let range = Range(match.range, in: text),
                      let kindRange = Range(match.range(at: 1), in: text), let valueRange = Range(match.range(at: 2), in: text) else { continue }
                let provider = String(text[kindRange]).lowercased()
                let key: String
                switch provider {
                case "tmdb", "tmdbid": key = "tmdb"
                case "imdb", "imdbid": key = "imdb"
                case "tvdb", "tvdbid": key = "tvdb"
                case "tvmaze": key = "tvmaze"
                default: key = "bangumi"
                }
                work.result.providerIDs[key] = String(text[valueRange]).lowercased()
                text.replaceSubrange(range, with: " ")
            }
        }

        // Extras suffix: "-trailer".
        var isExtra = false
        if text.utf8.contains(where: { $0 == 0x2D || $0 == 0x2E }),
           let match = firstMatch(extraSuffixRegex, in: text), let range = Range(match.range, in: text) {
            isExtra = true
            text.removeSubrange(range)
        }

        // Dates (daily shows) and H.264 style codec names, before dots turn into separators.
        text = protectDates(text)
        if text.contains(".26") {
            text = codecDotRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1$2")
        }

        var tokens = tokenise(text)
        if !isFolder, var bracketed = parseBracketedEpisode(tokens, parentHasSeason: parentHasSeason, maxYear: maxYear) {
            bracketed.providerIDs = work.result.providerIDs
            if isExtra { bracketed.kind = .extra }
            else if bracketed.season == 0 { bracketed.kind = .special }
            let quotedContext = quotedListOrdinal.map { QuotedOrdinalContext(ordinal: $0, unsplitTitle: "") }
            return (bracketed, quotedContext)
        }
        var leadingYear: Int?

        // Leading release group, leading year forms.
        if let first = tokens.first, first.bracket == "[" || first.bracket == "{" {
            let group = tokens.prefix { $0.group == first.group }
            let isLeadingBareEpisode = group.count == 1 && tokens.count > group.count
                && tokens[group.count].bracket != nil
                && parseBracketEpisodeGroup(Array(group), allowBareNumber: true) != nil
            if !isLeadingBareEpisode && !(group.count == 1 && bareYear(first.text, maxYear: maxYear) != nil) && tokens.count > group.count {
                tokens.removeFirst(group.count)
                work.result.hasReleaseGroup = true
                // "[Group][Title][05]": the second bracket is the title when more brackets follow.
                if let second = tokens.first, second.bracket == "[", titleLike(tokens.prefix { $0.group == second.group }.map(\.text)) {
                    let count = tokens.prefix { $0.group == second.group }.count
                    if tokens.count > count, tokens[count].bracket != nil {
                        for index in 0..<count { tokens[index].bracket = nil; tokens[index].group = -1 }
                    }
                }
            }
        }
        if tokens.count > 2, tokens[1].text == "-", tokens[1].bracket == nil, let year = bareYear(tokens[0].text, maxYear: maxYear), tokens[0].bracket == nil {
            leadingYear = year
            tokens.removeFirst(2)
        }
        if let leadingYear { work.result.year = leadingYear }

        var titleTokens: [Token] = []
        var titleDone = false
        var collecting = false
        var index = 0

        let hasSeriesContext = parentHasSeason || tokensHaveSeriesContext(tokens)
        if let matched = matchLeadingChineseEpisodeSeason(
            tokens,
            isFolder: isFolder,
            hasGroup: work.result.hasReleaseGroup,
            hasSeriesContext: hasSeriesContext,
            maxYear: maxYear
        ) {
            titleTokens = matched.titleTokens
            if let year = matched.year, work.result.year == nil { work.result.year = year }
            work.result.season = matched.season
            work.result.episode = matched.episode
            if matched.hasReleaseGroup { work.result.hasReleaseGroup = true }
            titleDone = true
            collecting = true
            if let detached = matched.detachedRemainderToken {
                tokens.insert(detached, at: matched.remainderStartIndex)
            }
            index = matched.remainderStartIndex
        }
        func markerAt(_ i: Int) -> Marker? {
            classify(tokens, i, titleEmpty: titleTokens.isEmpty, isFolder: isFolder, hasGroup: work.result.hasReleaseGroup,
                     hasSeriesContext: hasSeriesContext || work.result.season != nil, maxYear: maxYear)
        }
        func tagLike(_ i: Int) -> Bool {
            guard i < tokens.count else { return false }
            return noiseLevel(tokens[i].text) != .none || markerAt(i) != nil
        }

        while index < tokens.count {
            let token = tokens[index]
            if !titleDone {
                // Bracket groups before any title text.
                if titleTokens.isEmpty, token.bracket != nil {
                    let group = tokens[index...].prefix { $0.group == token.group }
                    let words = group.map(\.text)
                    if group.count == 1, let year = bareYear(words[0], maxYear: maxYear) {
                        work.result.year = year
                        index += 1
                        continue
                    }
                    if titleLike(words), markerAt(index) == nil {
                        for var item in group { item.bracket = nil; item.group = -1; titleTokens.append(item) }
                        index += group.count
                        continue
                    }
                    index += group.count
                    continue
                }
                if token.bracket == nil || !titleTokens.isEmpty {
                    var stops = false
                    if token.bracket != nil {
                        stops = true
                    } else if let marker = markerAt(index), !marker.tailOnly {
                        stops = true
                    } else if bareYearQualifies(tokens, index, titleTokens: titleTokens, hasYear: work.result.year != nil, maxYear: maxYear, tagLike: tagLike) {
                        stops = true
                    } else {
                        switch noiseLevel(token.text) {
                        case .strong:
                            stops = !(titleTokens.isEmpty && isCJKTag(token.text))
                        case .weak:
                            stops = !titleTokens.isEmpty && (index + 1 >= tokens.count || tagLike(index + 1))
                        case .ultraWeak:
                            stops = !titleTokens.isEmpty && index + 1 < tokens.count && noiseLevel(tokens[index + 1].text) == .strong
                        case .none:
                            stops = false
                        }
                    }
                    if !stops {
                        titleTokens.append(token)
                        index += 1
                        continue
                    }
                    titleDone = true
                }
            }

            // After the title: markers, years, editions, then episode title words.
            if token.bracket != nil {
                let group = Array(tokens[index...].prefix { $0.group == token.group })
                if let marker = markerAt(index) {
                    marker.apply(&work)
                    collecting = marker.episodic
                    index += max(1, marker.consumed)
                    continue
                }
                collecting = false
                let words = group.map(\.text)
                if group.count == 1, let year = bareYear(words[0], maxYear: maxYear) {
                    work.result.year = year
                } else if let edition = editionText(words), work.result.edition == nil {
                    work.result.edition = edition
                }
                index += group.count
                continue
            }
            if let marker = markerAt(index) {
                marker.apply(&work)
                collecting = marker.episodic
                index += max(1, marker.consumed)
                continue
            }
            if !collecting, work.result.year == nil, let year = bareYear(token.text, maxYear: maxYear),
               (token.dotBefore || tagLike(index + 1) || index + 1 >= tokens.count
                || (index + 1 < tokens.count && languageTags.contains(tokens[index + 1].text.lowercased()))) {
                work.result.year = year
                index += 1
                continue
            }
            if index + 1 < tokens.count, ["director's", "director\u{2019}s", "directors"].contains(token.text.lowercased()), tokens[index + 1].text.lowercased() == "cut" {
                if work.result.edition == nil { work.result.edition = token.text + " " + tokens[index + 1].text }
                collecting = false
                index += 2
                continue
            }
            if editionWords.contains(token.text.lowercased()) {
                if work.result.edition == nil { work.result.edition = token.text }
                collecting = false
                index += 1
                continue
            }
            if noiseLevel(token.text) != .none {
                collecting = false
                index += 1
                continue
            }
            if collecting, token.text != "-" || !work.episodeTitleWords.isEmpty {
                work.episodeTitleWords.append(token.text)
            }
            index += 1
        }

        // A trailing number that was not taken as a year stays in the title; remember it.
        if work.result.year == nil, let last = titleTokens.last, titleTokens.count > 1, !last.dotBefore, let candidate = bareYear(last.text, maxYear: maxYear) {
            work.result.yearCandidate = candidate
        }

        // Title text.
        var words = titleTokens
        while let last = words.last, isDash(last.text) { words.removeLast() }
        while let first = words.first, isDash(first.text) { words.removeFirst() }
        let unsplitTitle = joinTitle(words)
        let (primary, alternate) = splitTitles(words)
        work.result.title = primary
        work.result.alternateTitle = alternate
        var episodeTitle = work.episodeTitleWords.joined(separator: " ")
        episodeTitle = episodeTitle.trimmingCharacters(in: episodeTitleTrimSet)
        if !episodeTitle.isEmpty { work.result.episodeTitle = restorePlaceholders(episodeTitle) }

        var result = work.result
        if isExtra { result.kind = .extra }
        if work.pack, result.episode == nil { result.kind = isFolder ? .seriesFolder : result.kind }
        if work.recap || (result.season == 0) || result.fractionalEpisode != nil { if result.kind != .extra { result.kind = .special } }
        if result.hasReleaseGroup, result.episode != nil || result.kind == .special || result.kind == .extra { result.animeHint = true }
        result.animeNumbered = work.viaDash
        if let quotedListOrdinal, result.episode == nil, result.fractionalEpisode == nil {
            result.listOrdinal = quotedListOrdinal
        }
        let quotedContext = quotedListOrdinal.map { QuotedOrdinalContext(ordinal: $0, unsplitTitle: unsplitTitle) }
        return (result, quotedContext)
    }

    // MARK: Fully bracketed episode leaves

    private static let bracketTechnicalWords: Set<String> = [
        "dolby", "vision", "audio", "sub", "subs", "ass", "srt", "pgs", "sup",
        "chs", "cht", "jpn", "eng", "kor", "gb", "big5", "raw", "rip", "mux",
        "pcm", "yuv420p", "yuv420p10", "bt2020", "bt709", "v2", "v3", "v4",
        "final", "uncensored", "dual-audio", "mkv", "mp4"
    ]

    private static let bracketTechnicalCJKTags: [String] = [
        "简日双语", "繁日双语", "简繁日", "简日", "繁日", "简中", "繁中",  // l10n-ignore: file name vocabulary, matched against names, never shown
        "日配", "国配", "字幕", "无字", "生肉", "熟肉", "压制", "特效"  // l10n-ignore: file name vocabulary, matched against names, never shown
    ]

    private static func isBracketTechnicalWord(_ word: String, maxYear: Int) -> Bool {
        let lower = word.lowercased()
        if lower.isEmpty { return true }
        if noiseLevel(word) != .none { return true }
        if languageTags.contains(lower) || bracketTechnicalWords.contains(lower) { return true }
        if fpsRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil { return true }
        if hexChecksumRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil { return true }
        if word.allSatisfy({ "-/+&|._".contains($0) }) { return true }
        // Check compound CJK tag made of cjkTags + bracketTechnicalCJKTags.
        var rest = Substring(word)
        let combinedCJK = cjkTags + bracketTechnicalCJKTags
        outer: while !rest.isEmpty {
            for tag in combinedCJK where rest.hasPrefix(tag) {
                rest = rest.dropFirst(tag.count)
                continue outer
            }
            return false
        }
        return true
    }

    private static func parseBracketSeasonGroup(_ group: [Token]) -> (season: Int, seasonEnd: Int?)? {
        if group.count == 1 {
            let text = group[0].text
            let lower = text.lowercased()
            if let m = seasonOnlyRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let season = self.group(m, 1, lower).flatMap(Int.init) {
                return (season, nil)
            }
            if let m = seasonRangeRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let first = self.group(m, 1, lower).flatMap(Int.init),
               let last = self.group(m, 2, lower).flatMap(Int.init) {
                return (first, last == first ? nil : last)
            }
            if let m = chineseSeasonRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let season = self.group(m, 1, text).flatMap(number), (0...99).contains(season) {
                return (season, nil)
            }
        } else if group.count == 2 {
            let firstLower = group[0].text.lowercased()
            if ["season", "series"].contains(firstLower),
               let m = rangeNumberRegex.firstMatch(in: group[1].text, range: NSRange(group[1].text.startIndex..., in: group[1].text)),
               let first = self.group(m, 1, group[1].text).flatMap(Int.init) {
                let last = self.group(m, 2, group[1].text).flatMap(Int.init)
                return (first, last == first ? nil : last)
            }
        }
        let compact = group.map(\.text).joined()
        if let m = chineseSeasonRegex.firstMatch(in: compact, range: NSRange(compact.startIndex..., in: compact)),
           let season = self.group(m, 1, compact).flatMap(number), (0...99).contains(season) {
            return (season, nil)
        }
        return nil
    }

    private static let excludedResolutionNumbers: Set<Int> = [360, 480, 540, 576, 720, 1080, 1440, 2160]

    private static func parseBracketEpisodeGroup(_ group: [Token], allowBareNumber: Bool) -> (episode: Int, episodeEnd: Int?)? {
        if group.count == 1 {
            let text = group[0].text
            let range = NSRange(text.startIndex..., in: text)
            if let m = episodeOnlyRegex.firstMatch(in: text, range: range),
               let ep = self.group(m, 1, text).flatMap(Int.init) {
                let end = self.group(m, 2, text).flatMap(Int.init)
                return (ep, end == ep ? nil : end)
            }
            if let m = chineseEpisodeRegex.firstMatch(in: text, range: range),
               let first = self.group(m, 1, text).flatMap(number) {
                let last = self.group(m, 2, text).flatMap(number)
                return (first, last == first ? nil : last)
            }
            if allowBareNumber,
               let m = bracketBareEpisodeRegex.firstMatch(in: text, range: range),
               let headText = self.group(m, 1, text),
               bareYear(headText, maxYear: 2099) == nil,
               let first = Int(headText), !excludedResolutionNumbers.contains(first) {
                let last = self.group(m, 2, text).flatMap(Int.init)
                if let last, excludedResolutionNumbers.contains(last) { return nil }
                return (first, last == first ? nil : last)
            }
        } else if group.count == 2 {
            let firstLower = group[0].text.lowercased()
            let second = group[1].text
            if ["ep", "e", "episode"].contains(firstLower),
               let m = bracketExplicitEpisodeNumberRegex.firstMatch(in: second, range: NSRange(second.startIndex..., in: second)),
               let first = self.group(m, 1, second).flatMap(Int.init) {
                let last = self.group(m, 2, second).flatMap(Int.init)
                return (first, last == first ? nil : last)
            }
        }
        let compact = group.map(\.text).joined()
        if let m = chineseEpisodeRegex.firstMatch(in: compact, range: NSRange(compact.startIndex..., in: compact)),
           let first = self.group(m, 1, compact).flatMap(number) {
            let last = self.group(m, 2, compact).flatMap(number)
            return (first, last == first ? nil : last)
        }
        return nil
    }

    private static func parseBracketSeasonEpisodeGroup(_ group: [Token]) -> (season: Int, episode: Int, episodeEnd: Int?)? {
        guard group.count == 1 else { return nil }
        let text = group[0].text
        let range = NSRange(text.startIndex..., in: text)
        if let m = seasonEpisodeRegex.firstMatch(in: text, range: range),
           let season = self.group(m, 1, text).flatMap(Int.init),
           let episode = self.group(m, 2, text).flatMap(Int.init) {
            let tail = self.group(m, 3, text).map { ints(in: $0) } ?? []
            let end = tail.last.flatMap { $0 != episode ? $0 : nil }
            return (season, episode, end)
        }
        return nil
    }

    private static func parseBracketSeasonFractionalEpisodeGroup(_ group: [Token]) -> String? {
        guard group.count == 1 else { return nil }
        let text = group[0].text
        let range = NSRange(text.startIndex..., in: text)
        guard let m = seasonFractionalEpisodeRegex.firstMatch(in: text, range: range),
              let whole = self.group(m, 2, text), let frac = self.group(m, 3, text) else { return nil }
        return canonicalFractionalEpisode(whole: whole, fraction: frac)
    }

    private static func parseBracketFractionalEpisodeGroup(_ group: [Token], allowBareNumber: Bool, excludeBareChannel: Bool = false) -> String? {
        if group.count == 1 {
            let text = group[0].text
            let range = NSRange(text.startIndex..., in: text)
            if let m = episodeFractionalOnlyRegex.firstMatch(in: text, range: range),
               let whole = self.group(m, 1, text), let frac = self.group(m, 2, text),
               let canonical = canonicalFractionalEpisode(whole: whole, fraction: frac) {
                return canonical
            }
            if let m = chineseFractionalEpisodeRegex.firstMatch(in: text, range: range),
               let whole = self.group(m, 1, text), let frac = self.group(m, 2, text),
               let canonical = canonicalFractionalEpisode(whole: whole, fraction: frac) {
                return canonical
            }
            if allowBareNumber {
                if excludeBareChannel, ["2.1", "5.1", "7.1"].contains(text) { return nil }
                if let canonical = fractionalEpisodeToken(text) { return canonical }
            }
        } else if group.count == 2 {
            let firstLower = group[0].text.lowercased()
            if ["ep", "e", "episode"].contains(firstLower),
               let canonical = fractionalEpisodeToken(group[1].text) {
                return canonical
            }
        }
        let compact = group.map(\.text).joined()
        if let m = chineseFractionalEpisodeRegex.firstMatch(in: compact, range: NSRange(compact.startIndex..., in: compact)),
           let whole = self.group(m, 1, compact), let frac = self.group(m, 2, compact) {
            return canonicalFractionalEpisode(whole: whole, fraction: frac)
        }
        return nil
    }

    private static func normalizedSpecialTag(_ raw: String) -> String {
        switch raw.lowercased() {
        case "ova", "ovas": return "OVA"
        case "oad": return "OAD"
        case "sp": return "SP"
        case "特别篇", "特別篇": return "特别篇"  // l10n-ignore: file name vocabulary, matched against names
        case "总集篇", "總集篇": return "总集篇"  // l10n-ignore: file name vocabulary, matched against names
        case "番外", "番外篇": return "番外"  // l10n-ignore: file name vocabulary, matched against names
        case "特典": return "特典"  // l10n-ignore: file name vocabulary, matched against names
        default: return raw.uppercased()
        }
    }

    private static func parseBracketSpecialGroup(_ group: [Token]) -> (tag: String, episode: Int?, animeHint: Bool)? {
        if group.count == 1 {
            let text = group[0].text
            let lower = text.lowercased()
            if let m = specialRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let rawTag = self.group(m, 1, lower) {
                let episode = self.group(m, 2, lower).flatMap(Int.init)
                let tag = normalizedSpecialTag(rawTag)
                return (tag, episode, tag == "OVA" || tag == "OAD")
            }
            if let m = chineseSpecialGroupRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let rawTag = self.group(m, 1, text) {
                let episode = self.group(m, 2, text).flatMap(Int.init)
                return (normalizedSpecialTag(rawTag), episode, false)
            }
        } else if group.count == 2 {
            let first = group[0].text
            let firstLower = first.lowercased()
            let second = group[1].text
            if let m = bracketExplicitSpecialNumberRegex.firstMatch(in: second, range: NSRange(second.startIndex..., in: second)),
               let num = self.group(m, 1, second).flatMap(Int.init) {
                if ["ova", "ovas", "oad", "sp"].contains(firstLower) {
                    let tag = normalizedSpecialTag(firstLower)
                    return (tag, num, tag == "OVA" || tag == "OAD")
                }
                if chineseSpecialKeywords.contains(first) {
                    return (normalizedSpecialTag(first), num, false)
                }
            }
        }
        return nil
    }

    /// Parses a leaf name composed of leading bracket groups (optionally followed by trailing unbracketed text when
    /// at least one bracket group follows the season/episode/special slot) starting with `[season][episode]`,
    /// `[season][fraction]`, `[season][special]`, `[S01E01]`, `[S01E08.5]`, `[episode]`, `[fraction]`, or `[special]`.
    private static func parseBracketedEpisode(_ tokens: [Token], parentHasSeason: Bool, maxYear: Int) -> ParsedMediaTitle? {
        guard !tokens.isEmpty, tokens.first?.bracket == "[" else { return nil }
        let trailingStart = tokens.firstIndex { $0.bracket == nil } ?? tokens.count
        let bracketTokens = tokens[..<trailingStart]
        let trailingTokens = tokens[trailingStart...]
        // Reject mixed shapes like `[Group] Title [1080p]` where brackets reappear after plain words.
        guard trailingTokens.allSatisfy({ $0.bracket == nil }) else { return nil }

        var groups: [[Token]] = []
        for token in bracketTokens {
            if let last = groups.last?.last, last.group == token.group {
                groups[groups.count - 1].append(token)
            } else {
                groups.append([token])
            }
        }
        guard let firstGroup = groups.first, firstGroup.first?.bracket == "[" else { return nil }

        var result = ParsedMediaTitle()
        var nextIndex: Int

        if groups.count >= 2, groups[1].first?.bracket == "[",
           let season = parseBracketSeasonGroup(firstGroup),
           let episode = parseBracketEpisodeGroup(groups[1], allowBareNumber: true) {
            result.season = season.season
            result.seasonEnd = season.seasonEnd
            result.episode = episode.episode
            result.episodeEnd = episode.episodeEnd
            nextIndex = 2
        } else if groups.count >= 2, groups[1].first?.bracket == "[",
                  parseBracketSeasonGroup(firstGroup) != nil,
                  let fractional = parseBracketFractionalEpisodeGroup(groups[1], allowBareNumber: true) {
            result.season = 0
            result.fractionalEpisode = fractional
            result.kind = .special
            nextIndex = 2
        } else if groups.count >= 2, groups[1].first?.bracket == "[",
                  parseBracketSeasonGroup(firstGroup) != nil,
                  let special = parseBracketSpecialGroup(groups[1]) {
            result.season = 0
            result.episode = special.episode
            result.specialTag = special.tag
            result.kind = .special
            result.animeHint = special.animeHint
            nextIndex = 2
        } else if let se = parseBracketSeasonEpisodeGroup(firstGroup) {
            result.season = se.season
            result.episode = se.episode
            result.episodeEnd = se.episodeEnd
            nextIndex = 1
        } else if let fractional = parseBracketSeasonFractionalEpisodeGroup(firstGroup) {
            result.season = 0
            result.fractionalEpisode = fractional
            result.kind = .special
            nextIndex = 1
        } else if let episode = parseBracketEpisodeGroup(
            firstGroup,
            allowBareNumber: parentHasSeason || (groups.count >= 2 && groups[1].first?.bracket == "[")
        ) {
            result.episode = episode.episode
            result.episodeEnd = episode.episodeEnd
            nextIndex = 1
        } else if let fractional = parseBracketFractionalEpisodeGroup(firstGroup, allowBareNumber: parentHasSeason, excludeBareChannel: true) {
            result.season = 0
            result.fractionalEpisode = fractional
            result.kind = .special
            nextIndex = 1
        } else if (groups.count >= 2 || parentHasSeason),
                  let special = parseBracketSpecialGroup(firstGroup),
                  !(groups.count >= 3 && titleLike(groups[1].map(\.text)) && parseBracketEpisodeGroup(groups[2], allowBareNumber: true) != nil) {
            result.season = 0
            result.episode = special.episode
            result.specialTag = special.tag
            result.kind = .special
            result.animeHint = special.animeHint
            nextIndex = 1
        } else {
            return nil
        }

        // Only accept trailing unbracketed text when at least one bracket group follows the slot, or the slot itself
        // is a season-0 special/decimal (prevents misparsing `[S01E05] Night Shift.mkv` while allowing `【S01】【OVA】星之梦境.mkv`).
        if !trailingTokens.isEmpty, groups.count <= nextIndex, result.season != 0 {
            return nil
        }

        for group in groups[nextIndex...] {
            let words = group.map(\.text)
            if group.count == 1, let year = bareYear(words[0], maxYear: maxYear) {
                if result.year == nil { result.year = year }
                continue
            }
            if words.allSatisfy({ isBracketTechnicalWord($0, maxYear: maxYear) }) {
                continue
            }
            if result.episodeTitle == nil {
                let candidate = restorePlaceholders(words.joined(separator: " "))
                    .trimmingCharacters(in: episodeTitleTrimSet)
                if !candidate.isEmpty, candidate.contains(where: { $0.isLetter || $0.isNumber }) {
                    result.episodeTitle = candidate
                }
            }
        }

        if result.episodeTitle == nil, !trailingTokens.isEmpty {
            let words = trailingTokens.map(\.text).filter { !isBracketTechnicalWord($0, maxYear: maxYear) && bareYear($0, maxYear: maxYear) == nil }
            let candidate = restorePlaceholders(words.joined(separator: " "))
                .trimmingCharacters(in: episodeTitleTrimSet)
            if !candidate.isEmpty, candidate.contains(where: { $0.isLetter || $0.isNumber }) {
                result.episodeTitle = candidate
            }
        }

        return result
    }

    /// True when the interior text of a bracket group is a season marker, an explicit episode marker,
    /// or made entirely of technical tags / checksums (used by generated-tile label fallback).
    static func isSeasonEpisodeOrTechnicalBracketGroup(_ rawText: String, maxYear: Int = defaultMaxYear()) -> Bool {
        let text = normalise(rawText)
        let tokens = tokenise(text)
        guard !tokens.isEmpty else { return true }
        if parseBracketSeasonGroup(tokens) != nil { return true }
        if parseBracketSeasonEpisodeGroup(tokens) != nil { return true }
        if parseBracketEpisodeGroup(tokens, allowBareNumber: false) != nil { return true }
        return tokens.map(\.text).allSatisfy { isBracketTechnicalWord($0, maxYear: maxYear) }
    }

    // MARK: Normalisation and tokenising

    private static let cjkPlaceholder: [Character: Character] = ["：": "\u{E000}", "！": "\u{E001}", "？": "\u{E002}"]  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let cjkRestore: [Character: Character] = ["\u{E000}": "：", "\u{E001}": "！", "\u{E002}": "？"]  // l10n-ignore: file name vocabulary, matched against names, never shown

    private static func isLatinAlnum(_ c: Character?) -> Bool {
        guard let c, let scalar = c.unicodeScalars.first else { return false }
        return scalar.isASCII && (c.isLetter || c.isNumber)
    }

    private static func isCJKChar(_ c: Character?) -> Bool {
        guard let scalar = c?.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xAC00...0xD7AF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }

    private static let normaliseReplacementMap: [Character: Character] = [
        "【": "[", "】": "]", "〔": "[", "〕": "]", "「": " ", "」": " ", "『": " ", "』": " ",  // l10n-ignore: file name vocabulary, matched against names, never shown
        "《": " ", "》": " ", "–": "-", "—": "-", "―": "-", "‐": "-", "\u{3000}": " "  // l10n-ignore: file name vocabulary, matched against names, never shown
    ]

    private static func normalise(_ input: String) -> String {
        if isAllASCII(input) {
            return input.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let chars = Array(input)
        // Full-width ！？，：；: after a Latin word they are ASCII plus a space, between CJK characters the
        // full-width mark survives (it is shown in the title, but never part of a match key).
        var staged: [Character] = []
        staged.reserveCapacity(chars.count)
        var index = 0
        while index < chars.count {
            let c = chars[index]
            let previous = staged.last
            let next = index + 1 < chars.count ? chars[index + 1] : nil
            if "！？，：；".contains(c) {  // l10n-ignore: file name vocabulary, matched against names, never shown
                if isLatinAlnum(previous) {
                    let ascii: Character = ["！": "!", "？": "?", "，": ",", "：": ":", "；": ";"][c]!  // l10n-ignore: file name vocabulary, matched against names, never shown
                    staged.append(ascii)
                    if isLatinAlnum(next) { staged.append(" ") }
                } else if let placeholder = cjkPlaceholder[c], isCJKChar(previous) || isCJKChar(next) {
                    staged.append(placeholder)
                } else {
                    staged.append(c)
                }
            } else {
                staged.append(c)
            }
            index += 1
        }
        let folded = String(staged).precomposedStringWithCompatibilityMapping
        let text = String(folded.map { normaliseReplacementMap[$0] ?? $0 })
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func restorePlaceholders(_ text: String) -> String {
        guard !isAllASCII(text) else { return text }
        return String(text.map { cjkRestore[$0] ?? $0 })
    }

    private static func protectDates(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 == 0x2D || $0 == 0x2E }), mayContainRegexDigit(text) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return dateRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1-$2-$3")
    }

    private static func flatSplit(_ text: String) -> [(String, Bool)] {
        var pieces: [(String, Bool)] = []
        var current = ""
        var dot = false
        var pendingDot = false
        let chars = Array(text)
        func flush() {
            if !current.isEmpty { pieces.append((current, dot)); current = "" }
        }
        for (i, c) in chars.enumerated() {
            if c == " " || c == "\t" || c == "_" {
                flush()
                pendingDot = c == "_"
            } else if c == "." {
                let before = i > 0 ? chars[i - 1] : nil
                let after = i + 1 < chars.count ? chars[i + 1] : nil
                // "5.1" and "2.0" are one token; "14.720p" and "2021.03" are not.
                let leftSingle = !(i >= 2 && chars[i - 2].isASCII && chars[i - 2].isNumber)
                let rightSingle = !(i + 2 < chars.count && chars[i + 2].isASCII && chars[i + 2].isNumber)
                if let before, let after, before.isASCII, after.isASCII, before.isNumber, after.isNumber, leftSingle, rightSingle, !current.isEmpty {
                    current.append(c)
                } else if shouldKeepFractionalDot(current: current, chars: chars, dotIndex: i) {
                    current.append(c)
                } else {
                    flush()
                    pendingDot = true
                }
            } else {
                if current.isEmpty { dot = pendingDot; pendingDot = false }
                current.append(c)
            }
        }
        flush()
        return pieces
    }

    private static func shouldKeepFractionalDot(current: String, chars: [Character], dotIndex i: Int) -> Bool {
        guard !current.isEmpty, i + 1 < chars.count else { return false }
        let d1 = chars[i + 1]
        guard d1.isASCII, d1 >= "1", d1 <= "9" else { return false }
        var end = i + 2
        if end < chars.count, chars[end].isASCII, chars[end].isNumber {
            let d2 = chars[end]
            let validTwoDigit = (d2 == "0") || (d1 == "2" && d2 == "5") || (d1 == "7" && d2 == "5")
            guard validTwoDigit else { return false }
            end += 1
        }
        if end < chars.count {
            let next = chars[end]
            if next == "." || (next.isASCII && (next.isNumber || next.isLetter)) {
                return false
            }
        }
        if (1...3).contains(current.count), current.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return true
        }
        let range = NSRange(current.startIndex..., in: current)
        if fractionalLeftPrefixRegex.firstMatch(in: current, range: range) != nil {
            return true
        }
        return chineseFractionalLeftPrefixRegex.firstMatch(in: current, range: range) != nil
    }

    private static func tokenise(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var group = 0
        var outside = ""
        let chars = Array(text)
        var i = 0
        func flushOutside() {
            for (piece, dot) in flatSplit(outside) {
                for part in splitChineseMarkers(piece) { tokens.append(Token(text: part, bracket: nil, group: -1, dotBefore: dot)) }
            }
            outside = ""
        }
        while i < chars.count {
            let c = chars[i]
            if c == "[" || c == "(" || c == "{" {
                let closer: Character = c == "[" ? "]" : c == "(" ? ")" : "}"
                if let j = chars[(i + 1)...].firstIndex(of: closer) {
                    flushOutside()
                    group += 1
                    for (piece, _) in flatSplit(String(chars[(i + 1)..<j])) {
                        for part in splitChineseMarkers(piece) { tokens.append(Token(text: part, bracket: c, group: group, dotBefore: false)) }
                    }
                    i = j + 1
                    continue
                }
                outside.append(" ")
            } else if c == "]" || c == ")" || c == "}" {
                outside.append(" ")
            } else {
                outside.append(c)
            }
            i += 1
        }
        flushOutside()
        return tokens
    }

    /// "暗夜值班第05集" becomes "暗夜值班", "第05集".
    private static func splitChineseMarkers(_ piece: String) -> [String] {
        guard piece.contains("第") else { return [piece] }  // l10n-ignore: file name vocabulary, matched against names, never shown
        let range = NSRange(piece.startIndex..., in: piece)
        guard let match = chineseGluedRegex.firstMatch(in: piece, range: range), let marker = Range(match.range, in: piece) else { return [piece] }
        var parts: [String] = []
        let before = String(piece[..<marker.lowerBound])
        let after = String(piece[marker.upperBound...])
        if !before.isEmpty { parts.append(before) }
        parts.append(String(piece[marker]))
        if !after.isEmpty { parts += splitChineseMarkers(after) }
        return parts
    }

    // MARK: Token classes

    private enum NoiseLevel { case none, ultraWeak, weak, strong }

    private static let strongTags: Set<String> = [
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "bdmv", "web-dl", "webdl", "webrip", "web-rip", "hdtv", "pdtv", "tvrip",
        "dvdrip", "dvdscr", "hdrip", "hdcam", "camrip", "remux", "uhd", "fhd", "hevc", "avc", "xvid", "divx", "av1", "vc1", "vc-1",
        "h264", "h265", "x264", "x265",
        "10bit", "8bit", "12bit", "10-bit", "8-bit", "12-bit", "hi10p", "hi10", "hi444pp", "hi444p", "hi444",
        "ma10p", "ma8p", "ma10", "ma8", "main10", "main10p", "yuv420p10le", "yuv444p10", "yuv444p10le",
        "hdr10", "hdr10+", "hdr10plus", "dovi", "hlg", "eac3", "ac3", "dts", "dts-hd", "dtshd",
        "dts-x", "truehd", "flac", "aac", "opus", "lpcm", "atmos", "hevc-10bit"
    ]
    private static let weakTags: Set<String> = ["hd", "3d", "hdr", "sdr", "sbs", "hsbs", "fsbs", "htab", "hou", "imax", "remastered", "extended",
                                                  "unrated", "uncut", "proper", "repack", "internal", "theatrical", "criterion", "dd", "ddp"]
    private static let ultraWeakTags: Set<String> = ["web", "dvd", "bd", "dv", "ma", "cam"]
    private static let editionWords: Set<String> = ["remastered", "extended", "unrated", "uncut", "imax", "theatrical", "criterion"]

    private static let cjkTags: [String] = [
        "国粤双语", "简繁中字", "简繁内封", "中英字幕", "国语中字", "日语中字", "中文字幕", "内嵌字幕", "特效字幕", "未删减", "修复版",  // l10n-ignore: file name vocabulary, matched against names, never shown
        "国粤", "国语", "粤语", "日语", "英语", "韩语", "双语", "中字", "简繁", "简体", "繁体", "内封", "内嵌", "外挂", "高清", "超清", "蓝光", "无水印"  // l10n-ignore: file name vocabulary, matched against names, never shown
    ]

    private static func isCJKTag(_ token: String) -> Bool {
        guard let firstByte = token.utf8.first, firstByte >= 0x80 else { return false }
        var rest = Substring(token)
        outer: while !rest.isEmpty {
            for tag in cjkTags where rest.hasPrefix(tag) {
                rest = rest.dropFirst(tag.count)
                continue outer
            }
            return false
        }
        return true
    }

    private static let codecTags: Set<String> = ["h264", "h265", "x264", "x265", "hevc", "10bit", "8bit"]

    private static func noiseLevel(_ token: String) -> NoiseLevel {
        let lower = token.lowercased()
        if lower.isEmpty { return .none }
        if strongTags.contains(lower) { return .strong }
        if isCJKTag(token) { return .strong }
        if mayContainRegexDigit(lower), matchesRegex(resolutionRegex, in: lower) { return .strong }
        if isCodecTagWithTrailingNewline(lower) { return .strong }
        if mayStartAudioTag(lower), matchesRegex(audioRegex, in: lower) { return .strong }
        if isCRCChecksum(token) { return .strong }
        if weakTags.contains(lower) { return .weak }
        if isAudioChannelLayout(lower) { return .weak }
        if ultraWeakTags.contains(lower) { return .ultraWeak }
        // "x264-GRP", "HEVC-10bit", "5.1-GRP": a tag with a release group or flavour glued on.
        if let hyphen = lower.firstIndex(of: "-"), hyphen != lower.startIndex {
            let head = String(lower[..<hyphen])
            if strongTags.contains(head)
                || isCodecTagWithTrailingNewline(head)
                || (mayStartAudioTag(head) && matchesRegex(audioRegex, in: head))
                || (mayContainRegexDigit(head) && matchesRegex(resolutionRegex, in: head))
                || isAudioChannelLayout(head) { return .strong }
        }
        return .none
    }

    private static func isDash(_ text: String) -> Bool { text == "-" || text == ":" }

    /// The latest year a name may carry: next year, for films announced ahead of their release.
    public static func defaultMaxYear(now: Date = Date()) -> Int {
        Calendar(identifier: .gregorian).component(.year, from: now) + 1
    }

    /// A four-digit number is a year when it lies in 1900...maxYear; a later number is never one.
    private static func bareYear(_ text: String, maxYear: Int) -> Int? {
        guard text.count == 4, text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text), (1900...2099).contains(value), value <= maxYear else { return nil }
        return value
    }

    private static func titleLike(_ words: [String]) -> Bool {
        guard !words.isEmpty else { return false }
        let joined = words.joined(separator: " ")
        if joined.allSatisfy({ $0.isNumber || $0 == " " }) { return false }
        if words.allSatisfy({ noiseLevel($0) != .none }) { return false }
        return joined.contains { $0.isLetter }
    }

    private static func editionText(_ words: [String]) -> String? {
        let joined = words.joined(separator: " ")
        let lower = joined.lowercased()
        for key in ["cut", "extended", "imax", "remaster", "unrated", "uncut", "theatrical", "criterion"] where lower.contains(key) { return joined }
        return nil
    }

    private static func bareYearQualifies(_ tokens: [Token], _ index: Int, titleTokens: [Token], hasYear: Bool, maxYear: Int, tagLike: (Int) -> Bool) -> Bool {
        let token = tokens[index]
        guard token.bracket == nil, !titleTokens.isEmpty, !hasYear, bareYear(token.text, maxYear: maxYear) != nil else { return false }
        let isLast = index + 1 >= tokens.count
        if tagLike(index + 1) { return true }
        // "Title.2019.KOREAN.1080p": a language word right after the year ends the title.
        if index + 1 < tokens.count, languageTags.contains(tokens[index + 1].text.lowercased()) { return true }
        // "Title - 2019": the year after a dash that closes the name.
        if isLast, index > 0, isDash(tokens[index - 1].text) { return true }
        // Scene style: "Title.2019.mkv".
        return token.dotBefore && isLast
    }

    // MARK: Markers

    private static func number(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        return chineseNumber(text)
    }

    private static func chineseNumber(_ text: String) -> Int? {
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "壹": 1, "二": 2, "两": 2, "兩": 2, "貳": 2,  // l10n-ignore: file name vocabulary
            "三": 3, "參": 3, "四": 4, "肆": 4, "五": 5, "伍": 5, "六": 6, "陸": 6,  // l10n-ignore: file name vocabulary
            "七": 7, "柒": 7, "八": 8, "捌": 8, "九": 9, "玖": 9  // l10n-ignore: file name vocabulary
        ]
        guard !text.isEmpty else { return nil }
        let hasUnit = text.contains(where: { $0 == "十" || $0 == "拾" || $0 == "百" || $0 == "佰" })  // l10n-ignore: file name vocabulary
        if !hasUnit {
            guard text.count <= 4, text.allSatisfy({ digits[$0] != nil }) else { return nil }
            var value = 0
            for c in text { value = value * 10 + digits[c]! }
            return value
        }
        var total = 0
        var pendingDigit: Int?
        var sawHundred = false
        var sawTen = false
        var sawZero = false
        for c in text {
            if c == "百" || c == "佰" {  // l10n-ignore: file name vocabulary
                guard !sawHundred, !sawTen, !sawZero else { return nil }
                if let d = pendingDigit, d == 0 { return nil }
                total += (pendingDigit ?? 1) * 100
                pendingDigit = nil
                sawHundred = true
            } else if c == "十" || c == "拾" {  // l10n-ignore: file name vocabulary
                guard !sawTen, !sawZero else { return nil }
                if let d = pendingDigit, d == 0 { return nil }
                if sawHundred, pendingDigit == nil { return nil }
                total += (pendingDigit ?? 1) * 10
                pendingDigit = nil
                sawTen = true
            } else if let d = digits[c] {
                if d == 0 {
                    guard (sawHundred || sawTen), pendingDigit == nil, !sawZero else { return nil }
                    sawZero = true
                } else {
                    guard pendingDigit == nil else { return nil }
                    pendingDigit = d
                    sawZero = false
                }
            } else {
                return nil
            }
        }
        guard !sawZero else { return nil }
        return total + (pendingDigit ?? 0)
    }

    private static func ints(in text: String) -> [Int] {
        let range = NSRange(text.startIndex..., in: text)
        return digitsRegex.matches(in: text, range: range).compactMap { Range($0.range, in: text).flatMap { Int(text[$0]) } }
    }

    private static func classify(_ tokens: [Token], _ i: Int, titleEmpty: Bool, isFolder: Bool, hasGroup: Bool,
                                 hasSeriesContext: Bool, maxYear: Int) -> Marker? {
        let token = tokens[i]
        let text = token.text
        let lower = text.lowercased()
        let b0 = lower.utf8.first
        let next: Token? = i + 1 < tokens.count ? tokens[i + 1] : nil
        let nextIsPlain = next.map { $0.bracket == nil } ?? false

        if token.bracket == nil, lower == "-" {
            // "Title - 05": anime style episode number.
            if let next, nextIsPlain, mayContainRegexDigit(next.text), matchesRegex(dashEpisodeNumberRegex, in: next.text),
               let value = Int(next.text.prefix { $0.isNumber }),
               // A year-shaped number is not an episode number, whether or not it is a plausible release year.
               bareYear(String(next.text.prefix { $0.isNumber }), maxYear: 2099) == nil {
                return Marker(consumed: 2, episodic: false) { work in
                    work.result.episode = value
                    work.viaDash = true
                }
            }
            if let next, nextIsPlain, noiseLevel(next.text) == .none, let frac = fractionalEpisodeToken(next.text),
               isHalfOrQuarterFraction(frac) || hasSeriesContext {
                return Marker(consumed: 2, episodic: true) { work in
                    work.result.season = 0
                    work.result.episode = nil
                    work.result.fractionalEpisode = frac
                    work.result.kind = .special
                    work.viaDash = true
                    work.sawSeasonZeroMarker = true
                }
            }
            return nil
        }

        if mayStartSeasonToken(lower) {
            if text.utf8.contains(0x2E),
               let m = firstMatch(seasonFractionalEpisodeRegex, in: text),
               let whole = group(m, 2, text), let fracPart = group(m, 3, text),
               let frac = canonicalFractionalEpisode(whole: whole, fraction: fracPart) {
                return Marker(consumed: 1, episodic: true) { work in
                    work.result.season = 0
                    work.result.episode = nil
                    work.result.fractionalEpisode = frac
                    work.result.kind = .special
                    work.sawSeasonZeroMarker = true
                }
            }
            if let m = firstMatch(seasonEpisodeRegex, in: text), let season = group(m, 1, text).flatMap(Int.init), let episode = group(m, 2, text).flatMap(Int.init) {
                let tail = group(m, 3, text).map { ints(in: $0) } ?? []
                return Marker(consumed: 1, episodic: true) { work in
                    work.result.season = season
                    work.result.episode = episode
                    if let last = tail.last, last != episode { work.result.episodeEnd = last }
                }
            }
            if let m = firstMatch(seasonOnlyRegex, in: lower), let season = group(m, 1, lower).flatMap(Int.init) {
                if let next, nextIsPlain,
                   next.text.utf8.contains(0x2E),
                   let e = firstMatch(episodeFractionalOnlyRegex, in: next.text),
                   let whole = group(e, 1, next.text), let fracPart = group(e, 2, next.text),
                   let frac = canonicalFractionalEpisode(whole: whole, fraction: fracPart) {
                    return Marker(consumed: 2, episodic: true) { work in
                        work.result.season = 0
                        work.result.episode = nil
                        work.result.fractionalEpisode = frac
                        work.result.kind = .special
                        work.sawSeasonZeroMarker = true
                    }
                }
                if let next, nextIsPlain, let e = firstMatch(episodeOnlyRegex, in: next.text),
                   let episode = group(e, 1, next.text).flatMap(Int.init) {
                    let tail = group(e, 2, next.text).flatMap(Int.init)
                    return Marker(consumed: 2, episodic: true) { work in
                        work.result.season = season
                        work.result.episode = episode
                        if let tail, tail != episode { work.result.episodeEnd = tail }
                    }
                }
                return Marker(consumed: 1) { work in work.result.season = season }
            }
            if lower.utf8.contains(0x2D),
               let m = firstMatch(seasonRangeRegex, in: lower),
               let first = group(m, 1, lower).flatMap(Int.init), let last = group(m, 2, lower).flatMap(Int.init) {
                return Marker(consumed: 1) { work in work.result.season = first; if last != first { work.result.seasonEnd = last } }
            }
        }
        if let b0, mayBeRegexDigit(b0), lower.utf8.contains(0x78),
           let m = firstMatch(crossRegex, in: lower),
           let season = group(m, 1, lower).flatMap(Int.init), let episode = group(m, 2, lower).flatMap(Int.init) {
            let end = group(m, 3, lower).flatMap(Int.init)
            return Marker(consumed: 1, episodic: true) { work in
                work.result.season = season
                work.result.episode = episode
                if let end, end != episode { work.result.episodeEnd = end }
            }
        }
        if mayStartEpisodeToken(lower) {
            if text.utf8.contains(0x2E),
               let m = firstMatch(episodeFractionalOnlyRegex, in: text),
               let whole = group(m, 1, text), let fracPart = group(m, 2, text),
               let frac = canonicalFractionalEpisode(whole: whole, fraction: fracPart) {
                return Marker(consumed: 1, episodic: true) { work in
                    work.result.season = 0
                    work.result.episode = nil
                    work.result.fractionalEpisode = frac
                    work.result.kind = .special
                    work.sawSeasonZeroMarker = true
                }
            }
            if let m = firstMatch(episodeOnlyRegex, in: text), let episode = group(m, 1, text).flatMap(Int.init) {
                let end = group(m, 2, text).flatMap(Int.init)
                return Marker(consumed: 1, episodic: true) { work in
                    work.result.episode = episode
                    if let end, end != episode { work.result.episodeEnd = end }
                }
            }
        }
        if token.bracket == nil, ["ep", "e", "episode"].contains(lower), let next, nextIsPlain {
            if let frac = fractionalEpisodeToken(next.text) {
                return Marker(consumed: 2, episodic: true) { work in
                    work.result.season = 0
                    work.result.episode = nil
                    work.result.fractionalEpisode = frac
                    work.result.kind = .special
                    work.sawSeasonZeroMarker = true
                }
            }
            if let m = firstMatch(rangeNumberRegex, in: next.text),
               let first = group(m, 1, next.text).flatMap(Int.init) {
                let last = group(m, 2, next.text).flatMap(Int.init)
                return Marker(consumed: 2, episodic: true) { work in
                    work.result.episode = first
                    if let last, last != first { work.result.episodeEnd = last }
                }
            }
        }
        if token.bracket == nil, ["season", "series"].contains(lower), let next, nextIsPlain,
           let m = firstMatch(rangeNumberRegex, in: next.text),
           let first = group(m, 1, next.text).flatMap(Int.init) {
            let last = group(m, 2, next.text).flatMap(Int.init)
            return Marker(consumed: 2) { work in
                work.result.season = first
                if let last, last != first { work.result.seasonEnd = last }
            }
        }
        if text.utf8.first == 0xE7, text.hasPrefix("第") {  // l10n-ignore: file name vocabulary, matched against names, never shown
            if text.utf8.contains(0x2E),
               let m = firstMatch(chineseFractionalEpisodeRegex, in: text),
               let whole = group(m, 1, text), let fracPart = group(m, 2, text),
               let frac = canonicalFractionalEpisode(whole: whole, fraction: fracPart) {
                return Marker(consumed: 1, episodic: true) { work in
                    work.result.season = 0
                    work.result.episode = nil
                    work.result.fractionalEpisode = frac
                    work.result.kind = .special
                    work.sawSeasonZeroMarker = true
                }
            }
            if let m = firstMatch(chineseEpisodeRegex, in: text), let first = group(m, 1, text).flatMap(number) {
                let last = group(m, 2, text).flatMap(number)
                return Marker(consumed: 1, episodic: false) { work in
                    work.result.episode = first
                    if let last, last != first { work.result.episodeEnd = last }
                }
            }
            if let m = firstMatch(chineseSeasonRegex, in: text), let season = group(m, 1, text).flatMap(number), (0...99).contains(season) {
                return Marker(consumed: 1) { work in work.result.season = season }
            }
            if token.bracket == nil, text == "第", i + 2 < tokens.count, tokens[i + 1].bracket == nil, tokens[i + 2].bracket == nil,  // l10n-ignore: file name vocabulary
               tokens[i + 2].text == "季", let season = number(tokens[i + 1].text), (0...99).contains(season) {  // l10n-ignore: file name vocabulary
                return Marker(consumed: 3) { work in work.result.season = season }
            }
        }
        if ((b0 == 0x6F && (lower.hasPrefix("ova") || lower.hasPrefix("oad"))) || (b0 == 0x73 && lower.hasPrefix("sp"))),
           let m = firstMatch(specialRegex, in: lower) {
            let rawTag = group(m, 1, lower) ?? ""
            let glued = group(m, 2, lower).flatMap(Int.init)
            var value = glued
            var consumed = 1
            if value == nil, let next, nextIsPlain, mayContainRegexDigit(next.text), matchesRegex(oneToThreeDigitsRegex, in: next.text),
               ["ova", "oad", "ovas"].contains(rawTag) {
                value = Int(next.text)
                consumed = 2
            }
            let isOVA = rawTag != "sp"
            if rawTag != "sp" || value != nil {
                let numberValue = value
                let normalizedTag = normalizedSpecialTag(rawTag)
                return Marker(consumed: consumed, episodic: true) { work in
                    work.result.season = 0
                    work.result.episode = numberValue
                    work.result.specialTag = work.result.specialTag ?? normalizedTag
                    work.result.animeHint = isOVA || work.result.animeHint
                    work.sawSeasonZeroMarker = true
                }
            }
        }
        if b0 == 0x6E, (lower.hasPrefix("ncop") || lower.hasPrefix("nced")),
           matchesRegex(creditlessRegex, in: lower) {
            return Marker(consumed: 1) { work in work.result.kind = .extra; work.result.animeHint = true }
        }
        if (b0 == 0x63 || b0 == 0x64 || b0 == 0x70), mayContainRegexDigit(lower),
           let m = firstMatch(partGluedRegex, in: lower), let part = group(m, 2, lower).flatMap(Int.init) {
            return Marker(consumed: 1) { work in work.result.part = part }
        }
        if token.bracket == nil, ["part", "pt"].contains(lower), let next, nextIsPlain, mayContainRegexDigit(next.text), matchesRegex(oneOrTwoDigitsRegex, in: next.text),
           let part = Int(next.text) {
            return Marker(consumed: 2) { work in work.result.part = part }
        }
        if token.bracket == "[", (hasGroup || hasSeriesContext), !titleEmpty,
           (i + 1 >= tokens.count || tokens[i + 1].group != token.group), (i == 0 || tokens[i - 1].group != token.group) {
            if let m = firstMatch(bracketBareEpisodeRegex, in: text),
               let headText = group(m, 1, text),
               bareYear(headText, maxYear: 2099) == nil,
               let first = Int(headText), !excludedResolutionNumbers.contains(first) {
                let last = group(m, 2, text).flatMap(Int.init)
                if last == nil || !excludedResolutionNumbers.contains(last!) {
                    return Marker(consumed: 1) { work in
                        if work.result.episode == nil {
                            work.result.episode = first
                            if let last, last != first { work.result.episodeEnd = last }
                            if hasGroup { work.viaDash = true }
                        }
                    }
                }
            }
            if noiseLevel(text) == .none, let frac = fractionalEpisodeToken(text),
               isHalfOrQuarterFraction(frac) || hasSeriesContext {
                return Marker(consumed: 1) { work in
                    if work.result.episode == nil && work.result.fractionalEpisode == nil {
                        work.result.season = 0
                        work.result.fractionalEpisode = frac
                        work.result.kind = .special
                        work.viaDash = true
                        work.sawSeasonZeroMarker = true
                    }
                }
            }
        }
        if token.bracket == nil {
            if lower == "complete" || text == "完结" || text == "完結" {  // l10n-ignore: file name vocabulary, matched against names, never shown
                return Marker(consumed: 1, tailOnly: true) { work in work.pack = true }
            }
            if text == "全集" || text == "全季" || text == "合集" {  // l10n-ignore: file name vocabulary, matched against names, never shown
                return Marker(consumed: 1) { work in work.pack = true }
            }
            if stripSingleTrailingNewline(text).hasSuffix("集"),  // l10n-ignore: file name vocabulary, matched against names, never shown
               let m = firstMatch(packCountRegex, in: text), let count = group(m, 2, text).flatMap(Int.init) {
                return Marker(consumed: 1) { work in work.pack = true; work.result.episodeCount = count }
            }
            if ["剧场版", "电影版", "劇場版"].contains(text) {  // l10n-ignore: file name vocabulary, matched against names, never shown
                return Marker(consumed: 1) { work in work.result.isSeriesMovie = true; work.result.animeHint = true }
            }
            if text == "总集篇" || text == "總集篇" {  // l10n-ignore: file name vocabulary, matched against names, never shown
                return Marker(consumed: 1, episodic: true) { work in
                    work.recap = true
                    work.result.season = 0
                    work.result.specialTag = work.result.specialTag ?? "总集篇"  // l10n-ignore: file name vocabulary, matched against names
                }
            }
            if text.utf8.count >= 10, let first = text.utf8.first, mayBeRegexDigit(first), text.utf8.contains(0x2D),
               matchesRegex(isoDateRegex, in: text) {
                return Marker(consumed: 1, episodic: false) { work in work.result.airDate = text }
            }
            if ["director's", "director\u{2019}s", "directors"].contains(lower), let next, next.text.lowercased() == "cut" {
                let edition = text + " " + next.text
                return Marker(consumed: 2) { work in if work.result.edition == nil { work.result.edition = edition } }
            }
        }
        return nil
    }

    private static func group(_ match: NSTextCheckingResult, _ index: Int, _ text: String) -> String? {
        guard index < match.numberOfRanges, let range = Range(match.range(at: index), in: text), !range.isEmpty else { return nil }
        return String(text[range])
    }

    // MARK: Dual titles

    private static func containsCJK(_ text: String) -> Bool { text.contains { isCJKChar($0) } }

    private static func joinTitle(_ tokens: [Token]) -> String {
        var pieces: [String] = []
        var i = 0
        while i < tokens.count {
            // "A.B.C." acronyms: single letters that were separated by dots.
            if tokens[i].text.count == 1, tokens[i].text.first?.isLetter == true, tokens[i].text.first?.isASCII == true {
                var j = i
                while j + 1 < tokens.count, tokens[j + 1].dotBefore, tokens[j + 1].text.count == 1, tokens[j + 1].text.first?.isASCII == true, tokens[j + 1].text.first?.isLetter == true { j += 1 }
                if j > i {
                    pieces.append(tokens[i...j].map(\.text).joined(separator: ".") + ".")
                    i = j + 1
                    continue
                }
            }
            pieces.append(tokens[i].text)
            i += 1
        }
        return restorePlaceholders(pieces.joined(separator: " ")).trimmingCharacters(in: titleTrimSet)
    }

    private static func splitTitles(_ words: [Token]) -> (String, String?) {
        guard !words.isEmpty else { return ("", nil) }
        // Explicit separators.
        if let split = words.firstIndex(where: { $0.text == "/" || ["aka", "a.k.a"].contains($0.text.lowercased()) }), split > 0, split + 1 < words.count {
            return (joinTitle(Array(words[..<split])), joinTitle(Array(words[(split + 1)...])))
        }
        // CJK run followed by a Latin run (or the other way round).
        let flags = words.map { containsCJK($0.text) }
        if flags.contains(true), flags.contains(false) {
            var changes = 0
            for k in 1..<flags.count where flags[k] != flags[k - 1] { changes += 1 }
            if changes == 1, let cut = (1..<flags.count).first(where: { flags[$0] != flags[$0 - 1] }) {
                let first = Array(words[..<cut]), second = Array(words[cut...])
                let latin = flags[0] ? second : first
                if latin.contains(where: { $0.text.filter(\.isLetter).count >= 2 }) {
                    return (joinTitle(first), joinTitle(second))
                }
            }
        }
        return (joinTitle(words), nil)
    }

    // MARK: Camera and screen recording names

    private static func parseDeviceName(_ name: String) -> ParsedMediaTitle? {
        guard let firstByte = name.utf8.first else { return nil }
        let loweredFirst = (firstByte >= 0x41 && firstByte <= 0x5A) ? (firstByte + 32) : firstByte
        if mayContainRegexDigit(name) {
            if loweredFirst == 0x64 || loweredFirst == 0x69 || loweredFirst == 0x6D || loweredFirst == 0x70 || loweredFirst == 0x76 || loweredFirst == 0x77 {
                if let m = firstMatch(cameraRegex, in: name), let digits = group(m, 1, name), digits.count >= 8 {
                    var result = ParsedMediaTitle()
                    result.kind = .homeVideo
                    let year = digits.prefix(4), month = digits.dropFirst(4).prefix(2), day = digits.dropFirst(6).prefix(2)
                    result.recordedDate = "\(year)-\(month)-\(day)"
                    return result
                }
            }
            if loweredFirst == 0x64 || loweredFirst == 0x67 || loweredFirst == 0x69 || loweredFirst == 0x6D || loweredFirst == 0x70 || loweredFirst == 0x76 || loweredFirst == 0x77 {
                if matchesRegex(genericCameraRegex, in: name) {
                    var result = ParsedMediaTitle()
                    result.kind = .homeVideo
                    return result
                }
            }
            if loweredFirst >= 0x80 || loweredFirst == 0x64 || loweredFirst == 0x6B || loweredFirst == 0x6D || loweredFirst == 0x71 || loweredFirst == 0x73 || loweredFirst == 0x74 || loweredFirst == 0x77 {
                if matchesRegex(appExportRegex, in: name) {
                    var result = ParsedMediaTitle()
                    result.kind = .homeVideo
                    return result
                }
            }
        }
        if loweredFirst == 0x73 || loweredFirst >= 0x80, let m = firstMatch(screenRecordingRegex, in: name) {
            var result = ParsedMediaTitle()
            result.kind = .recording
            if let date = group(m, 1, name) { result.recordedDate = date }
            return result
        }
        return nil
    }

    // MARK: Context from parent folders

    private static let unusableGenericStems: Set<String> = [
        "video", "movie", "film", "main", "index", "untitled", "output", "clip", "file"
    ]

    private static func isUnusableStem(_ stem: String) -> Bool {
        let lower = stem.lowercased()
        if lower.count >= 8, lower.allSatisfy({ $0.isHexDigit }), lower.contains(where: { $0.isNumber }), lower.contains(where: { $0.isLetter }) { return true }
        let stripped = stripSingleTrailingNewline(lower)
        if stripped.utf8.count == 36, stripped.utf8.contains(0x2D), matchesRegex(uuidStemRegex, in: lower) { return true }
        if stripped.utf8.count == lower.utf8.count {
            return unusableGenericStems.contains(lower)
        }
        return unusableGenericStems.contains(String(stripped))
    }

    private static func isOpaqueLeafTitle(_ title: String, maxYear: Int) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if isUnusableStem(trimmed) { return true }
        if trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return bareYear(trimmed, maxYear: maxYear) == nil
        }
        if trimmed.contains(where: \.isNumber), !PreparedTitle.looksLikeATitle(trimmed) {
            return true
        }
        return false
    }

    private enum ScriptFamily { case cjk, latin, other }

    private static func scriptFamily(_ text: String) -> ScriptFamily {
        let hasCJK = containsCJK(text)
        let hasLatin = text.contains { $0.isASCII && $0.isLetter }
        if hasCJK && !hasLatin { return .cjk }
        if hasLatin && !hasCJK { return .latin }
        return .other
    }

    private static func isDifferentScript(_ a: String, _ b: String) -> Bool {
        let sa = scriptFamily(a), sb = scriptFamily(b)
        return (sa == .cjk && sb == .latin) || (sa == .latin && sb == .cjk)
    }

    private enum ContentNode {
        case weakUnit(String)
        case titled(ParsedMediaTitle)
    }

    private static func classifyAncestorFolder(_ rawFolder: String, maxYear: Int) -> FolderClass {
        let trimmed = trimFolderName(rawFolder)
        guard !trimmed.isEmpty, trimmed != "/" else { return .stop }
        let folded = trimAndFoldFolderName(rawFolder)
        if let role = UnitRoleWord.classify(folded), role != .specials {
            var roleParsed = ParsedMediaTitle()
            roleParsed.title = trimmed
            return .titled(roleParsed)
        }
        if specialsFolderRegex.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) != nil {
            return .specials
        }
        if let season = seasonNumber(ofFolderName: folded, maxYear: maxYear) {
            return season == 0 ? .specials : .season(season)
        }
        if SeriesFilmRules.isFilmsFolderName(folded) { return .films }
        if SeriesFilmRules.isAncillarySeriesSubfolderName(folded) { return .ancillary }
        if SeriesFilmRules.isStopContainerFolderName(folded) { return .stop }
        if let unit = weakUnitFolderLabel(folded) { return .weakUnit(unit) }
        if isQualityOrReleaseOnlyFolder(folded, maxYear: maxYear) { return .qualityOnly }
        let parsed = parseLeaf(trimmed, isFolder: true, maxYear: maxYear)
        if parsed.title.isEmpty {
            if let season = parsed.season, (0...99).contains(season) {
                return season == 0 ? .specials : .season(season)
            }
            return .qualityOnly
        }
        return .titled(parsed)
    }

    private enum FolderClass {
        case stop
        case season(Int)
        case specials
        case films
        case ancillary
        case qualityOnly
        case weakUnit(String)
        case titled(ParsedMediaTitle)
    }

    private static func applyContext(
        to result: inout ParsedMediaTitle,
        quotedContext: QuotedOrdinalContext?,
        leafName: String,
        isFolder: Bool,
        parents: [String],
        maxYear: Int
    ) {
        guard result.kind != .homeVideo, result.kind != .recording else { return }

        // Walk upward from nearest folder to farthest (at most 4 levels), stopping at generic/root containers.
        var folderSeason: Int?
        var seasonBeforeFirstContent = false
        var filmsBeforeFirstContent = false
        var firstFilmsFolder: String?
        var firstContent: ContentNode?
        var firstContentRawFolder: String?
        var firstContentFromStop = false
        var secondContent: ParsedMediaTitle?

        walk: for folder in parents.reversed() {
            switch classifyAncestorFolder(folder, maxYear: maxYear) {
            case .stop:
                // S8: a generic-named folder directly above a season folder (e.g. `TV/Show/Season 02/E05.mkv`)
                // still supplies the series name for weak/empty leaves, while remaining a stop beyond it.
                if seasonBeforeFirstContent, firstContent == nil {
                    let parsedStop = parseLeaf(trimFolderName(folder), isFolder: true, maxYear: maxYear)
                    if !parsedStop.title.isEmpty {
                        firstContent = .titled(parsedStop)
                        firstContentRawFolder = folder
                        firstContentFromStop = true
                    }
                }
                break walk
            case .specials:
                if folderSeason == nil { folderSeason = 0 }
                if firstContent == nil { seasonBeforeFirstContent = true }
            case .season(let s):
                if folderSeason == nil { folderSeason = s }
                if firstContent == nil { seasonBeforeFirstContent = true }
            case .films:
                if firstContent == nil {
                    filmsBeforeFirstContent = true
                    if firstFilmsFolder == nil { firstFilmsFolder = folder }
                }
            case .ancillary, .qualityOnly:
                break
            case .weakUnit(let unit):
                if firstContent == nil {
                    firstContent = .weakUnit(unit)
                    firstContentRawFolder = folder
                }
            case .titled(let parsedFolder):
                if firstContent == nil {
                    firstContent = .titled(parsedFolder)
                    firstContentRawFolder = folder
                } else if secondContent == nil {
                    secondContent = parsedFolder
                    break walk
                }
            }
        }

        func applyUnitComposite(_ identity: UnitCompositeIdentity, enclosing: ParsedMediaTitle) {
            result.title = identity.compositeTitle
            result.year = identity.subfolderYear
            result.alternateTitle = nil
            result.enclosingSeriesTitle = enclosing.title
            result.enclosingSeriesYear = enclosing.year
            result.subfolderTitle = identity.unitTitle
            if result.providerIDs.isEmpty { result.providerIDs = enclosing.providerIDs }
            if enclosing.hasReleaseGroup { result.animeHint = result.animeHint || enclosing.animeHint }
        }

        // Folder itself (e.g. `DriveTitleDetailSource` / `identifyFolder` / `parse(path: ".../ 0/")`).
        if isFolder {
            let trimmedLeaf = trimAndFoldFolderName(leafName)
            if weakUnitFolderLabel(trimmedLeaf) != nil {
                if case .titled(let enclosing)? = firstContent,
                   let identity = unitCompositeIdentity(enclosingTitle: enclosing.title, enclosingYear: enclosing.year, subfolderName: leafName, maxYear: maxYear) {
                    applyUnitComposite(identity, enclosing: enclosing)
                } else {
                    result.title = ""
                }
                return
            }
            if seasonNumber(ofFolderName: trimmedLeaf, maxYear: maxYear) != nil {
                if let s = seasonNumber(ofFolderName: trimmedLeaf, maxYear: maxYear) {
                    result.season = s
                    result.seasonFromFolder = s > 0
                    if s == 0 { result.kind = .special }
                }
                if case .titled(let enclosing)? = firstContent {
                    result.title = enclosing.title
                    result.year = enclosing.year
                    result.alternateTitle = enclosing.alternateTitle
                    if result.providerIDs.isEmpty { result.providerIDs = enclosing.providerIDs }
                }
                return
            }
            let isNonSpecialRole = UnitRoleWord.classify(trimmedLeaf).map { $0 != .specials } ?? false
            if !result.title.isEmpty, result.year == nil, result.season == nil,
               isNonSpecialRole || (!SeriesFilmRules.isGenericContainerFolderName(trimmedLeaf)
                && !SeriesFilmRules.isFilmsFolderName(trimmedLeaf)
                && !SeriesFilmRules.isAncillarySeriesSubfolderName(trimmedLeaf)),
               case .titled(let enclosing)? = firstContent,
               (enclosing.year != nil || isNonSpecialRole),
               let identity = unitCompositeIdentity(enclosingTitle: enclosing.title, enclosingYear: enclosing.year, subfolderName: leafName, maxYear: maxYear),
               identity.isComposite {
                applyUnitComposite(identity, enclosing: enclosing)
            }
            return
        }

        let hasQuotedOrdinal = quotedContext != nil
        // A folder that cannot be a work title (empty, or only a year) does not adopt a quoted-ordinal file:
        // the file stays a bare file whose quoted text is the title.
        if hasQuotedOrdinal, case .titled(let folder)? = firstContent,
           folder.title.isEmpty || bareYear(folder.title, maxYear: maxYear) != nil {
            firstContent = nil
            secondContent = nil
        }
        let leafHasStandaloneYearOnly = result.title.isEmpty && result.year != nil && result.episode == nil && result.season == nil && result.fractionalEpisode == nil
        let leafIsWeak = (result.title.isEmpty && !leafHasStandaloneYearOnly)
            || (result.year == nil && isOpaqueLeafTitle(result.title, maxYear: maxYear))
            || hasQuotedOrdinal

        func promoteQuotedOrdinalToEpisode() {
            guard let quoted = quotedContext else { return }
            if result.episodeTitle == nil, !quoted.unsplitTitle.isEmpty {
                result.episodeTitle = quoted.unsplitTitle
            }
            if result.episode == nil, result.fractionalEpisode == nil {
                result.episode = quoted.ordinal
            }
            result.listOrdinal = nil
            result.title = ""
            result.alternateTitle = nil
            result.year = nil
            result.yearCandidate = nil
        }

        // Case A: File inside a season or specials folder (possibly via a transparent quality folder).
        if seasonBeforeFirstContent, let folderSeason {
            if result.season == nil {
                result.season = folderSeason
                result.seasonFromFolder = folderSeason > 0
            }
            if hasQuotedOrdinal {
                promoteQuotedOrdinalToEpisode()
            } else if result.episode == nil, result.airDate == nil, !result.title.isEmpty, result.kind == .movie || result.kind == .unknown {
                if result.episodeTitle == nil { result.episodeTitle = result.title }
                result.title = ""
                result.alternateTitle = nil
            }
            if folderSeason == 0 { result.kind = .special }

            switch firstContent {
            case .weakUnit(let unit):
                if let enclosing = secondContent, (result.title.isEmpty || leafIsWeak),
                   let identity = unitCompositeIdentity(enclosingTitle: enclosing.title, enclosingYear: enclosing.year, subfolderName: firstContentRawFolder ?? unit, maxYear: maxYear) {
                    applyUnitComposite(identity, enclosing: enclosing)
                }
            case .titled(let seriesFolder):
                if result.title.isEmpty || leafIsWeak {
                    result.title = seriesFolder.title
                    result.alternateTitle = result.alternateTitle ?? seriesFolder.alternateTitle
                    if result.year == nil { result.year = seriesFolder.year }
                    if result.providerIDs.isEmpty { result.providerIDs = seriesFolder.providerIDs }
                    if seriesFolder.hasReleaseGroup { result.animeHint = result.animeHint || seriesFolder.animeHint }
                } else if !firstContentFromStop, isDifferentScript(result.title, seriesFolder.title) {
                    // D1.6: cross-script leaf in a season folder keeps folder title as primary and leaf as alternateTitle.
                    let leafTitle = result.title
                    result.title = seriesFolder.title
                    result.year = result.year ?? seriesFolder.year
                    result.alternateTitle = leafTitle
                    if result.providerIDs.isEmpty { result.providerIDs = seriesFolder.providerIDs }
                } else if result.year == nil, titleKey(title: result.title, year: nil) == titleKey(title: seriesFolder.title, year: nil) {
                    result.year = seriesFolder.year
                }
            case nil:
                break
            }
            return
        }

        // Case B: File sitting directly inside a films folder (e.g. `剧场版合集/【Ⅰ 起源】【01】.mkv`):
        // preserve distinct leaf identity so multiple films in one films folder never collapse onto the series key.
        // When there is no enclosing series folder above a dated folder whose name matches a films word
        // (e.g. `Movies/Film (2014)/Film.mkv`), restore the 0.6.1 title+year from that dated folder (S8).
        if filmsBeforeFirstContent {
            if case .titled(let enclosing)? = firstContent {
                result.enclosingSeriesTitle = enclosing.title
                result.enclosingSeriesYear = enclosing.year
                if result.year == nil, !result.title.isEmpty,
                   titleKey(title: result.title, year: nil) == titleKey(title: enclosing.title, year: nil) {
                    result.year = enclosing.year
                }
            } else if result.title.isEmpty, let filmsFolder = firstFilmsFolder {
                let parsedFilms = parseLeaf(trimFolderName(filmsFolder), isFolder: true, maxYear: maxYear)
                if !parsedFilms.title.isEmpty, parsedFilms.year != nil {
                    result.title = parsedFilms.title
                    result.year = result.year ?? parsedFilms.year
                }
            }
            return
        }

        // Case C: Weak unit folder (` 0`, `2`, `II`, `Ⅱ`, …) directly above the file (D1.4, A2, B1).
        if case .weakUnit(let unit)? = firstContent {
            if let enclosing = secondContent, leafIsWeak,
               let identity = unitCompositeIdentity(enclosingTitle: enclosing.title, enclosingYear: enclosing.year, subfolderName: firstContentRawFolder ?? unit, maxYear: maxYear) {
                if hasQuotedOrdinal {
                    promoteQuotedOrdinalToEpisode()
                } else if result.episode == nil, result.fractionalEpisode == nil,
                          let bareEp = bareWeakUnitEpisode(from: leafName) {
                    result.episode = bareEp
                }
                applyUnitComposite(identity, enclosing: enclosing)
            }
            return
        }

        // Case D: Titled folder above the file (season pack, dated folder, role-word folder, or named subfolder — D1.5, S1, A3).
        guard case .titled(let nearestFolder)? = firstContent else { return }
        if let nearestSeason = nearestFolder.season, (0...99).contains(nearestSeason) {
            if result.season == nil {
                result.season = nearestSeason
                result.seasonFromFolder = nearestSeason > 0
            }
            if nearestSeason == 0 { result.kind = .special }
        }
        if leafIsWeak {
            if hasQuotedOrdinal {
                promoteQuotedOrdinalToEpisode()
            }
            let rawSub = firstContentRawFolder ?? nearestFolder.title
            let isNonSpecialRole = UnitRoleWord.classify(rawSub).map { $0 != .specials } ?? false
            if nearestFolder.year == nil, nearestFolder.season == nil, let enclosing = secondContent,
               (enclosing.year != nil || isNonSpecialRole),
               let identity = unitCompositeIdentity(enclosingTitle: enclosing.title, enclosingYear: enclosing.year, subfolderName: rawSub, maxYear: maxYear),
               identity.isComposite {
                // D1.5 / S1 / A3: named subfolder (no year) under a dated enclosing folder (or role-word folder) -> composite title.
                applyUnitComposite(identity, enclosing: enclosing)
            } else {
                // Subfolder with its own year, or enclosing folder has no year: take subfolder title alone.
                result.title = nearestFolder.title
                result.alternateTitle = result.alternateTitle ?? nearestFolder.alternateTitle
                if result.year == nil { result.year = nearestFolder.year }
                if result.providerIDs.isEmpty { result.providerIDs = nearestFolder.providerIDs }
                if nearestFolder.hasReleaseGroup { result.animeHint = result.animeHint || nearestFolder.animeHint }
            }
        } else if result.year == nil, titleKey(title: result.title, year: nil) == titleKey(title: nearestFolder.title, year: nil) {
            result.year = nearestFolder.year
        }
    }

    /// A bare 1–3 digit leaf (`01.mkv`, `2.mkv`, `105.mkv`, excluding 0) inside a weak unit folder gets that number
    /// as its episode, matching `TitleDetailFolderDiscoverer.bareDigitIndex` (B1).
    private static func bareWeakUnitEpisode(from rawName: String) -> Int? {
        let stem = stripMediaExtension(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...3).contains(stem.count),
              stem.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(stem), (1...999).contains(value) else { return nil }
        return value
    }

    private static func finalizeKind(_ result: inout ParsedMediaTitle, isFolder: Bool) {
        result.isAbsoluteEpisode = result.animeNumbered && result.season == nil && result.episode != nil
        switch result.kind {
        case .homeVideo, .recording, .extra, .seriesFolder: return
        default: break
        }
        if result.kind == .special { return }
        if result.season == 0 || result.fractionalEpisode != nil { result.kind = .special; return }
        if result.episode != nil || result.airDate != nil || (result.season != nil && !isFolder) {
            result.kind = .episode
        } else if result.season != nil, isFolder {
            result.kind = .seriesFolder
        } else if result.title.isEmpty {
            result.kind = .unknown
        } else {
            result.kind = .movie
        }
    }

    // MARK: Regular expressions & fast UTF-8 pre-guards

    private static let episodeTitleTrimSet = CharacterSet(charactersIn: " -:")
    private static let titleTrimSet = CharacterSet(charactersIn: " -")

    private static func isAllASCII(_ text: String) -> Bool {
        text.utf8.allSatisfy { $0 < 0x80 }
    }

    private static func mayBeRegexDigit(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || byte >= 0x80
    }

    private static func mayContainRegexDigit(_ text: String) -> Bool {
        text.utf8.contains { ($0 >= 0x30 && $0 <= 0x39) || $0 >= 0x80 }
    }

    private static func mayStartSeasonToken(_ lower: String) -> Bool {
        var it = lower.utf8.makeIterator()
        guard let b0 = it.next(), b0 == 0x73, let b1 = it.next() else { return false }
        return mayBeRegexDigit(b1) || lower.hasPrefix("season")
    }

    private static func mayStartEpisodeToken(_ lower: String) -> Bool {
        var it = lower.utf8.makeIterator()
        guard let b0 = it.next(), b0 == 0x65, let b1 = it.next() else { return false }
        return (mayBeRegexDigit(b1) || b1 == 0x70) && mayContainRegexDigit(lower)
    }

    private static func mayStartAudioTag(_ lower: String) -> Bool {
        guard let b0 = lower.utf8.first else { return false }
        return b0 == 0x61 || b0 == 0x64 || b0 == 0x65 || b0 == 0x66
    }

    private static func stripSingleTrailingNewlineIfPresent(_ text: String) -> Substring? {
        guard let lastByte = text.utf8.last,
              (lastByte >= 0x0A && lastByte <= 0x0D) || lastByte >= 0x80 else {
            return nil
        }
        return text.last?.isNewline == true ? text.dropLast() : nil
    }

    private static func stripSingleTrailingNewline(_ text: String) -> Substring {
        stripSingleTrailingNewlineIfPresent(text) ?? text[...]
    }

    private static func isCodecTagWithTrailingNewline(_ lower: String) -> Bool {
        guard let stripped = stripSingleTrailingNewlineIfPresent(lower) else { return false }
        return codecTags.contains(String(stripped))
    }

    private static func isCRCChecksum(_ text: String) -> Bool {
        let bytes = stripSingleTrailingNewline(text).utf8
        guard bytes.count == 8 else { return false }
        var hasDigit = false
        var hasUpperHex = false
        for b in bytes {
            if b >= 0x30 && b <= 0x39 { hasDigit = true }
            else if b >= 0x41 && b <= 0x46 { hasUpperHex = true }
            else { return false }
        }
        return hasDigit && hasUpperHex
    }

    private static func isAudioChannelLayout(_ text: String) -> Bool {
        var it = stripSingleTrailingNewline(text).utf8.makeIterator()
        guard let b0 = it.next(), b0 >= 0x31 && b0 <= 0x39,
              let b1 = it.next(), b1 == 0x2E,
              let b2 = it.next(), b2 == 0x30 || b2 == 0x31,
              it.next() == nil else { return false }
        return true
    }

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func matchesRegex(_ regex: NSRegularExpression, in text: String) -> Bool {
        firstMatch(regex, in: text) != nil
    }

    private static func rx(_ pattern: String, _ options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let oneOrTwoDigitsRegex = rx(#"^\d{1,2}$"#, [])
    private static let oneToThreeDigitsRegex = rx(#"^\d{1,3}$"#, [])
    private static let dashEpisodeNumberRegex = rx(#"^\d{1,4}(v\d)?$"#, [])
    private static let isoDateRegex = rx(#"^\d{4}-\d{2}-\d{2}$"#, [])
    private static let uuidStemRegex = rx(#"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, [])

    private static let idRegex = rx(#"[\[\{\(]\s*(tmdbid|tmdb|imdbid|imdb|tvdbid|tvdb|tvmaze|bangumi|bgm)\s*[-=:]\s*(tt\d+|\d+)\s*[\]\}\)]"#)
    private static let extraSuffixRegex = rx(#"(?:-(?:trailer|sample|featurette|behindthescenes|deleted|deletedscene|interview|scene|short)|\.(?:trailer|sample))\s*$"#)
    private static let dateRegex = rx(#"(?<!\d)((?:19|20)\d{2})[.\-]((?:0[1-9]|1[0-2]))[.\-]((?:0[1-9]|[12]\d|3[01]))(?!\d)"#)
    private static let codecDotRegex = rx(#"\b([hx])\.(26[45])\b"#)
    private static let digitsRegex = rx(#"\d+"#)
    private static let resolutionRegex = rx(#"^(?:hd)?\d{3,4}[pi]$|^[248]k$|^\d{3,4}[x×*]\d{3,4}[pi]?$"#)
    private static let fpsRegex = rx(#"^\d{2,3}fps$"#)
    private static let hexChecksumRegex = rx(#"^[0-9a-f]{8}$"#)
    private static let bracketBareEpisodeRegex = rx(#"^(\d{1,3})(?:v\d)?(?:-(\d{1,3}))?$"#)
    private static let bracketExplicitEpisodeNumberRegex = rx(#"^(\d{1,4})(?:v\d)?(?:-(\d{1,4}))?$"#)
    private static let bracketExplicitSpecialNumberRegex = rx(#"^(\d{1,3})(?:v\d)?$"#)
    private static let bareFractionalEpisodeRegex = rx(#"^(\d{1,3})\.([1-9]\d?)(?:v\d)?$"#)
    private static let fractionalLeftPrefixRegex = rx(#"^(?:s\d{1,2}e\d{1,3}|e(?:p(?:isode)?)?\d{1,3})$"#)
    private static let chineseFractionalLeftPrefixRegex = rx(#"第\d{1,3}$"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let seasonFractionalEpisodeRegex = rx(#"^s(\d{1,2})e(\d{1,3})\.([1-9]\d?)(?:v\d)?$"#)
    private static let episodeFractionalOnlyRegex = rx(#"^e(?:p(?:isode)?)?(\d{1,3})\.([1-9]\d?)(?:v\d)?$"#)
    private static let chineseFractionalEpisodeRegex = rx(#"^第(\d{1,3})\.([1-9]\d?)[集话話期回]$"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let chineseSpecialKeywords: Set<String> = ["特别篇", "特別篇", "总集篇", "總集篇", "番外", "番外篇", "特典"]  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let chineseSpecialGroupRegex = rx(#"^(特别篇|特別篇|总集篇|總集篇|番外篇|番外|特典)(\d{1,3})?$"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let audioRegex = rx(#"^(?:ddp?|dd\+|aac|ac3|eac3|dts|flac)\d?(?:\.\d)?$"#)
    private static let seasonEpisodeRegex = rx(#"^s(\d{1,2})e(\d{1,4})((?:-?e?\d{1,4})*+)$"#)
    private static let seasonOnlyRegex = rx(#"^(?:s|season)(\d{1,2})$"#)
    private static let seasonRangeRegex = rx(#"^s(\d{1,2})-s?(\d{1,2})$"#)
    private static let crossRegex = rx(#"^(\d{1,2})x(\d{2,3})(?:-(\d{2,3}))?$"#)
    private static let episodeOnlyRegex = rx(#"^e(?:p(?:isode)?)?(\d{1,4})(?:v\d)?(?:-e?(\d{1,4}))?$"#)
    private static let rangeNumberRegex = rx(#"^(\d{1,4})(?:-(\d{1,4}))?$"#)
    private static let chineseNum = "0-9零〇一二三四五六七八九十百两兩壹貳參肆伍陸柒捌玖拾佰"  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let chineseEpisodeRegex = rx("^第([\(chineseNum)]+)(?:[-~到至]([\(chineseNum)]+))?[集话話期回]$")  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let chineseSeasonRegex = rx("^第([\(chineseNum)]+)季$")  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let chineseSeasonSpacedRegex = rx("^第\\s*([\(chineseNum)]+)\\s*季$")  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let chineseGluedRegex = rx("第(?:\\d{1,3}\\.[1-9]\\d?[集话話期回]|[\(chineseNum)]+(?:[-~到至][\(chineseNum)]+)?[集话話期回季])")  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let specialRegex = rx(#"^(ova|oad|ovas|sp)(\d{1,3})?$"#)
    private static let creditlessRegex = rx(#"^(?:ncop|nced)\d{0,2}(?:v\d)?$"#)
    private static let partGluedRegex = rx(#"^(cd|disc|disk|part|pt)(\d{1,2})$"#)
    private static let packCountRegex = rx(#"^(?:全|(\d{1,3})-)(\d{1,3})集$"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let cameraRegex = rx(#"^(?:vid|img|mov|pxl|dsc|mvi|pano|wp|dji)[_-](\d{8})(?:[_-]\d{6})?"#)
    /// Camera counter names without a date: IMG_4821, DSC_0033, MVI_1234, GOPR0123, DJI_0042.
    private static let genericCameraRegex = rx(#"^(?:img|dsc|dscn|dscf|mvi|mov|vid|pxl|gopr|gh|gx|dji|pano|wp)[_ -]?\d{3,8}(?:[_-]\d+)*$"#)
    /// Names that chat and short-video apps give to exported clips: WeChat_2024..., mmexport1700..., wx_camera_..., douyin_...
    private static let appExportRegex = rx(#"^(?:wechat|wx[_-]?camera|mmexport|微信视频|qq[_-]?video|douyin|tiktok|kuaishou|snaptube|trim)[_ -]?\d{4,}"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let seasonTagRegex = rx(#"[★☆]\s*(?:\d{1,2}\s*月\s*(?:新番组|新番|番组|番)?|新番|连载|完结)\s*|\d{1,2}\s*月\s*(?:新番组|新番|番组)\s*"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let languageTags: Set<String> = ["korean", "french", "german", "spanish", "italian", "russian", "japanese", "chinese", "english",
                                                      "multi", "dual", "vostfr", "truefrench", "hindi", "thai", "swedish", "danish", "norwegian",
                                                      "dutch", "polish", "turkish", "portuguese", "cantonese", "mandarin"]
    private static let screenRecordingRegex = rx(#"^(?:screen ?recording|屏幕录制|录屏|screen_recording)[ _-]*(\d{4}-\d{2}-\d{2})?"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
    private static let specialsFolderRegex = rx(#"^(?:specials?|sps?|ovas?|oads?|特别篇|特別篇|特典|番外篇?)$"#)  // l10n-ignore: file name vocabulary, matched against names, never shown
}
