import Foundation

/// Finds and ranks sidecars for a media file and its companion folders.
public enum SubtitleLocator {
    /// Extensions treated as external subtitles.
    public static let supportedExtensions = SubtitleFormat.fileExtensions

    public enum ChineseScript: String, Equatable, Sendable {
        case simplified, traditional
    }

    public struct Candidate: Equatable, Sendable {
        public var url: URL
        public var score: Int
        public var language: String?
        public var script: ChineseScript?
        public var isForced: Bool

        public init(url: URL, score: Int, language: String? = nil, script: ChineseScript? = nil, isForced: Bool = false) {
            self.url = url
            self.score = score
            self.language = language
            self.script = script
            self.isForced = isForced
        }
    }

    public static func subtitleExtension(of url: URL) -> String? {
        let outer = url.pathExtension.lowercased()
        let ext = outer == "txt" ? url.deletingPathExtension().pathExtension.lowercased() : outer
        return supportedExtensions.contains(ext) ? ext : nil
    }

    static func urlWithSubtitleExtension(_ url: URL) -> URL {
        if url.pathExtension.lowercased() == "txt", subtitleExtension(of: url) != nil {
            return url.deletingPathExtension()
        }
        return url
    }

    public static func stem(of url: URL) -> String {
        urlWithSubtitleExtension(url).deletingPathExtension().lastPathComponent
    }

    /// Language names/codes used by release groups and classic subtitle
    /// suffix recognition; keys are lowercase tokens found in file names.
    private static let languageTokens: [String: String] = [
        "en": "en", "eng": "en", "english": "en",
        "ko": "ko", "kor": "ko", "korean": "ko",
        "ja": "ja", "jp": "ja", "jpn": "ja", "japanese": "ja",
        "zh": "zh", "chi": "zh", "zho": "zh", "chinese": "zh",
        "cn": "zh", "tw": "zh", "hk": "zh", "mandarin": "zh", "cantonese": "zh",
        "fr": "fr", "fre": "fr", "fra": "fr", "french": "fr",
        "de": "de", "ger": "de", "deu": "de", "german": "de",
        "es": "es", "spa": "es", "spanish": "es",
        "it": "it", "ita": "it", "italian": "it",
        "pt": "pt", "por": "pt", "portuguese": "pt", "pb": "pt",
        "ru": "ru", "rus": "ru", "russian": "ru",
        "uk": "uk", "ukr": "uk", "ukrainian": "uk",
        "pl": "pl", "pol": "pl", "polish": "pl",
        "nl": "nl", "dut": "nl", "nld": "nl", "dutch": "nl",
        "sv": "sv", "swe": "sv", "swedish": "sv",
        "no": "no", "nor": "no", "norwegian": "no",
        "da": "da", "dan": "da", "danish": "da",
        "fi": "fi", "fin": "fi", "finnish": "fi",
        "cs": "cs", "cze": "cs", "ces": "cs", "czech": "cs",
        "hu": "hu", "hun": "hu", "hungarian": "hu",
        "ro": "ro", "rum": "ro", "ron": "ro", "romanian": "ro",
        "tr": "tr", "tur": "tr", "turkish": "tr",
        "ar": "ar", "ara": "ar", "arabic": "ar",
        "he": "he", "heb": "he", "hebrew": "he",
        "th": "th", "tha": "th", "thai": "th",
        "vi": "vi", "vie": "vi", "vietnamese": "vi",
        "id": "id", "ind": "id", "indonesian": "id",
        "ms": "ms", "may": "ms", "malay": "ms",
        "el": "el", "gre": "el", "ell": "el", "greek": "el",
        "bg": "bg", "bul": "bg", "bulgarian": "bg",
        "sr": "sr", "srp": "sr", "serbian": "sr",
        "hr": "hr", "hrv": "hr", "croatian": "hr",
        "sk": "sk", "slo": "sk", "slk": "sk", "slovak": "sk",
        "sl": "sl", "slv": "sl", "slovenian": "sl",
        "et": "et", "est": "et", "estonian": "et",
        "lv": "lv", "lav": "lv", "latvian": "lv",
        "lt": "lt", "lit": "lt", "lithuanian": "lt",
        "fa": "fa", "per": "fa", "fas": "fa", "persian": "fa",
        "hi": "hi", "hin": "hi", "hindi": "hi",
        "ca": "ca", "cat": "ca", "catalan": "ca",
        "is": "is", "ice": "is", "isl": "is", "icelandic": "is",
        "sq": "sq", "alb": "sq", "sqi": "sq", "albanian": "sq",
        "mk": "mk", "mac": "mk", "mkd": "mk", "macedonian": "mk",
        "bs": "bs", "bos": "bs", "bosnian": "bs",
        "be": "be", "bel": "be", "belarusian": "be",
        "ka": "ka", "geo": "ka", "kat": "ka", "georgian": "ka",
        "hy": "hy", "arm": "hy", "hye": "hy", "armenian": "hy",
        "az": "az", "aze": "az", "azerbaijani": "az",
        "kk": "kk", "kaz": "kk", "kazakh": "kk",
        "uz": "uz", "uzb": "uz", "uzbek": "uz",
        "hi2": "hi"
    ]

    private static let simplifiedTags: Set<String> = [
        "sc", "chs", "gb", "gbk", "hans", "zh-hans", "zh-cn", "简", "简体", "简中", "简日",  // l10n-ignore: filename tokens
        "简体中文", "简体双语", "简中双语", "简日双语"  // l10n-ignore: filename tokens
    ]
    private static let traditionalTags: Set<String> = [
        "tc", "cht", "big5", "hant", "zh-hant", "zh-tw", "zh-hk", "繁", "繁体", "繁體", "繁中", "繁日",  // l10n-ignore: filename tokens
        "繁体中文", "繁體中文", "繁体双语", "繁體雙語", "繁中双语", "繁中雙語", "繁日双语", "繁日雙語"  // l10n-ignore: filename tokens
    ]
    private static let flags: Set<String> = ["forced", "sdh", "cc", "default"]
    private static let suffixSeparators: Set<Character> = [".", "_", "-", " ", "[", "("]
    private static let parts = try! NSRegularExpression(pattern: #"\[[^\[\]()]+\]|\([^\[\]()]+\)|[^\s._&\-\[\]()]+|[\[\]()]"#)
    private static let trackTag = try! NSRegularExpression(pattern: #"^track#?[0-9]+$"#)
    private static let trackNumber = try! NSRegularExpression(pattern: #"^#?[0-9]+$"#)

    private static let countryAliases: Set<String> = ["cn", "hk", "jp", "tw", "uk"]
    private static let dottedCodec = try! NSRegularExpression(pattern: #"\b([hx])\.(26[45])\b"#)
    private static let technicalWords = try! NSRegularExpression(pattern: #"(?:(?<![0-9])[0-9]\.[0-9](?![0-9])|[^ \t._])+"#)
    private static let technicalTag = try! NSRegularExpression(pattern: #"""
        ^(?: [0-9a-f]{8}
           | [0-9]{3,4}x[0-9]{3,4} | (?:hd)?\d{3,4}[pi] | [248]k
           | (?:8|10|12|16)-?bit | [hx]26[45]
           | (?:ddp?|dd\+|aac|ac3|eac3|dts|flac)\d?(?:\.\d)? | [1-9]\.[01]
        )$
        """#, options: .allowCommentsAndWhitespace)
    private static let technicalTags: Set<String> = [
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "bdmv", "web-dl", "webdl", "webrip", "web-rip", "hdtv", "pdtv", "tvrip",
        "dvdrip", "dvdscr", "hdrip", "hdcam", "camrip", "remux", "uhd", "fhd", "hevc", "avc", "xvid", "divx", "av1", "vc1", "vc-1",
        "hi10p", "hi10", "hdr10", "hdr10+", "hdr10plus", "dovi", "hlg", "eac3", "ac3", "dts", "dts-hd", "dtshd",
        "dts-x", "truehd", "flac", "aac", "opus", "lpcm", "atmos", "hevc-10bit", "web", "dvd", "bd", "dv", "ma", "cam",
        "hd", "hdr", "sdr", "dd", "ddp", "pcm", "mp3", "vorbis", "alac", "vp8", "vp9", "multi", "dual", "vostfr", "truefrench"
    ]
    private static let releaseGroup = try! NSRegularExpression(pattern: #"^(?:(?:group|grp)[a-z]?|release group|team|studio)$|[-_](?:group|grp|team|studio)$|(?:^|[\s_-])(?:raws|fansubs?|subs|encodes?)(?:$|[\s_-])"#)
    private static let cjkReleaseGroups = ["字幕组", "字幕組", "字幕社", "汉化组", "漢化組", "压制组", "壓制組"]  // l10n-ignore: filename tokens
    private static let gluedReleaseQualifier = try! NSRegularExpression(pattern: #"^(?:(?:season|series|part|cour|lv)(?:[0-9]+|one|two|three|four|five|six|seven|eight|nine|ten|[ivx]+)|(?:the)?(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|final|last)season|themovie|(?:theatrical|broadcast|streaming)cut)$"#)
    private static let releaseQualifiers: Set<String> = [
        "season", "series", "part", "cour", "lv", "final", "zoku", "sequel", "prequel", "next", "returns",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x",
        "tv", "movie", "film", "theatrical", "cut", "edition", "remake", "reboot", "revival", "spinoff", "recap", "special", "specials",
        "sp", "ova", "oad", "ncop", "nced", "pv", "menu"
    ]
    private static let cjkReleaseQualifiers = ["剧场版", "劇場版", "电影版", "電影版", "番外", "最終章", "最终章", "前編", "後編"]  // l10n-ignore: filename tokens

    private enum Match: Int {
        case tagged = 90, exact = 100
    }

    private struct Tags {
        var language: String?
        var script: ChineseScript?
        var isForced = false
        var allRecognized = true

        mutating func merge(_ tags: Tags) {
            if let script = tags.script { self.script = script }
            if let language = tags.language { self.language = language }
            isForced = isForced || tags.isForced
            allRecognized = allRecognized && tags.allRecognized
        }

        var detectedLanguage: String? { script == nil ? language : "zh" }
    }

    /// Single-selection order for the legacy playback path.
    public static func candidates(for mediaURL: URL, settings: SubtitleSettings,
                                  interfaceLanguage: String = FlayerL10n.current.rawValue,
                                  preferredLanguage: String = Locale.current.language.languageCode?.identifier ?? "") -> [URL] {
        var candidates = candidatesWithInfo(for: mediaURL, preferredLanguages: [preferredLanguage],
                                            interfaceLanguage: interfaceLanguage)
        if let full = candidates.firstIndex(where: { !$0.isForced }), full > 0 {
            let selected = candidates.remove(at: full)
            candidates.insert(selected, at: 0)
        }
        return candidates.map(\.url)
    }

    public static func candidatesWithInfo(for mediaURL: URL, preferredLanguage: String = "") -> [Candidate] {
        candidatesWithInfo(for: mediaURL, preferredLanguages: [preferredLanguage])
    }

    public static func candidatesWithInfo(for mediaURL: URL, preferredLanguages: [String],
                                          interfaceLanguage: String = FlayerL10n.current.rawValue) -> [Candidate] {
        guard mediaURL.isFileURL else { return [] }
        let parent = mediaURL.deletingLastPathComponent()
        guard let siblings = files(in: parent) else { return [] }
        let companions = siblings.filter { url in
            guard isCompanionDirectory(named: url.lastPathComponent) else { return false }
            guard let type = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return type.isDirectory == true && type.isSymbolicLink == false
        }
        let videos = siblings.filter { !$0.hasDirectoryPath && isVideoFile($0) }
        // Auto-discovery must not descend through a linked Subs folder, attach another
        // folder's sidecar through a symlink, or hand non-regular entries to the player.
        // The explicit Open Subtitle action is independent of this discovery policy.
        let subtitles = (siblings + companions.flatMap { files(in: $0) ?? [] }).filter { url in
            guard !url.hasDirectoryPath, subtitleExtension(of: url) != nil,
                  let type = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return type.isRegularFile == true && type.isSymbolicLink == false
        }
        return rankedCandidates(forBase: mediaURL.deletingPathExtension().lastPathComponent, among: subtitles,
                                preferredLanguages: preferredLanguages, interfaceLanguage: interfaceLanguage,
                                siblingVideos: videos)
    }

    /// Ranks listed subtitles with the video stem, optionally followed by recognized tags,
    /// dropping candidates that also match a more specific sibling video in the same folder.
    public static func rankedCandidates(forBase base: String, among files: [URL],
                                        preferredLanguages: [String] = [],
                                        interfaceLanguage: String = FlayerL10n.current.rawValue,
                                        siblingVideos: [URL] = []) -> [Candidate] {
        let languageRanks = preferredLanguageRanks(preferredLanguages)
        let moreSpecificBases = moreSpecificVideoBases(for: base, among: siblingVideos)
        var seen = Set<URL>()
        let candidates = files.compactMap { file -> Candidate? in
            guard subtitleExtension(of: file) != nil, seen.insert(file).inserted else { return nil }
            let name = stem(of: file)
            guard let (match, tags) = directMatch(name: name, base: base),
                  !moreSpecificBases.contains(where: { directMatch(name: name, base: $0) != nil }) else { return nil }
            let preferred = tags.detectedLanguage.flatMap { languageRanks[$0] } != nil
            return Candidate(url: file, score: match.rawValue + (preferred ? 25 : 0),
                             language: tags.detectedLanguage, script: tags.script, isForced: tags.isForced)
        }
        return sortCandidates(candidates, languageRanks: languageRanks, interfaceLanguage: interfaceLanguage)
    }

    static func preferredLanguageRanks(_ languages: [String]) -> [String: Int] {
        var ranks: [String: Int] = [:]
        for (index, code) in languages.enumerated() {
            let language = normalizeLanguage(code)
            if !language.isEmpty, ranks[language] == nil { ranks[language] = index }
        }
        return ranks
    }

    static func sortCandidates(_ candidates: [Candidate], languageRanks: [String: Int], interfaceLanguage: String) -> [Candidate] {
        let preferredScript: ChineseScript = FlayerL10n.Language.matching(interfaceLanguage) == .zhHant
            ? .traditional : .simplified
        func scriptRank(_ script: ChineseScript?) -> Int {
            guard let script else { return 1 }
            return script == preferredScript ? 0 : 2
        }
        return candidates.sorted { lhs, rhs in
            let leftLanguage = lhs.language.flatMap { languageRanks[$0] } ?? Int.max
            let rightLanguage = rhs.language.flatMap { languageRanks[$0] } ?? Int.max
            if leftLanguage != rightLanguage { return leftLanguage < rightLanguage }
            let leftScript = scriptRank(lhs.script)
            let rightScript = scriptRank(rhs.script)
            if leftScript != rightScript { return leftScript < rightScript }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let nameOrder = lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.url.absoluteString < rhs.url.absoluteString
        }
    }

    public static func bestMatch(for mediaURL: URL, preferredLanguage: String = "",
                                 interfaceLanguage: String = FlayerL10n.current.rawValue) -> URL? {
        let ranked = candidatesWithInfo(for: mediaURL, preferredLanguages: [preferredLanguage],
                                       interfaceLanguage: interfaceLanguage)
        return (ranked.first(where: { !$0.isForced }) ?? ranked.first)?.url
    }

    public static func language(fromSubtitle url: URL, relativeTo mediaURL: URL) -> String? {
        languageToken(in: stem(of: url), base: mediaURL.deletingPathExtension().lastPathComponent)
    }

    public static func languageToken(in name: String, base: String) -> String? {
        let suffix = remainder(of: name, after: base) ?? name.lowercased()
        return parseTags(in: suffix).detectedLanguage
    }

    static func isVideoFile(_ url: URL) -> Bool {
        PlaylistStore.isMediaFile(url) && !PlaylistStore.isAudioFile(url) && !PlaylistStore.isPlaylistFile(url)
    }

    private static func moreSpecificVideoBases(for base: String, among siblingVideos: [URL]) -> [String] {
        guard !base.isEmpty else { return [] }
        var seen = Set<String>()
        return siblingVideos.compactMap { file -> String? in
            guard !file.hasDirectoryPath, isVideoFile(file) else { return nil }
            let otherBase = file.deletingPathExtension().lastPathComponent
            guard let suffix = remainder(of: otherBase, after: base), !suffix.isEmpty,
                  seen.insert(otherBase.lowercased()).inserted else { return nil }
            return otherBase
        }
    }

    static func isCompanionDirectory(named name: String) -> Bool {
        ["subs", "subtitles", "sub"].contains(name.lowercased())
    }

    private static func files(in directory: URL) -> [URL]? {
        try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsHiddenFiles])
    }

    private static func normalizeLanguage(_ code: String) -> String {
        let lower = code.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return tags(for: lower)?.detectedLanguage
            ?? lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
            ?? lower
    }

    private static func directMatch(name: String, base: String) -> (Match, Tags)? {
        guard !base.isEmpty, let suffix = remainder(of: name, after: base)?.precomposedStringWithCompatibilityMapping else { return nil }
        if suffix.isEmpty { return (.exact, Tags()) }
        guard let first = suffix.first, suffixSeparators.contains(first) else { return nil }
        let tags = parseTags(in: suffix)
        return tags.allRecognized ? (.tagged, tags) : nil
    }

    private static func remainder(of name: String, after base: String) -> String? {
        guard let prefix = name.range(of: base, options: [.anchored, .caseInsensitive]) else { return nil }
        return name[prefix.upperBound...].lowercased()
    }

    private static func tagParts(in text: String) -> [String] {
        parts.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func tags(for token: String) -> Tags? {
        if simplifiedTags.contains(token) { return Tags(language: "zh", script: .simplified) }
        if traditionalTags.contains(token) { return Tags(language: "zh", script: .traditional) }
        if let language = languageTokens[token] { return Tags(language: language) }
        if flags.contains(token) { return Tags(isForced: token == "forced") }
        return nil
    }

    private static func isRecognizedGroup(_ content: String, parenthesized: Bool) -> Bool {
        let normalized = content.precomposedStringWithCompatibilityMapping.map { character -> Character in
            switch character {
            case "–", "—", "―", "‐": "-"
            case "「", "」", "『", "』", "《", "》": " "  // l10n-ignore: filename punctuation
            default: character
            }
        }
        let group = String(normalized).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let words = group.split { !$0.isLetter && !$0.isNumber }
        // A parenthesized country alias may identify a version of the title.
        if parenthesized, let first = words.first,
           words.contains("uk") || (words.count == 1 && countryAliases.contains(String(first))) {
            return false
        }
        guard !words.contains(where: { word in
            releaseQualifiers.contains(String(word)) || matches(gluedReleaseQualifier, String(word))
                || word.contains(where: { "期季部篇続續续".contains($0) })  // l10n-ignore: filename tokens
                || cjkReleaseQualifiers.contains(where: { word.contains($0) })
        }) else { return false }

        let technical = dottedCodec.stringByReplacingMatches(in: group, range: NSRange(group.startIndex..., in: group),
                                                              withTemplate: "$1$2")
        let tokens = technicalWords.matches(in: technical, range: NSRange(technical.startIndex..., in: technical)).compactMap { match in
            Range(match.range, in: technical).map { String(technical[$0]) }
        }
        if !tokens.isEmpty && tokens.allSatisfy({ token in
            if isTechnicalTag(token) { return true }
            let components = token.split { $0 == "-" || $0 == "&" }
            return components.count > 1 && components.allSatisfy { isTechnicalTag(String($0)) }
        }) { return true }

        // A release group needs a conventional group name and no episode digits.
        return group.contains(where: \.isLetter) && !group.contains(where: \.isNumber)
            && (matches(releaseGroup, group) || cjkReleaseGroups.contains(where: { group.contains($0) }))
    }

    private static func isTechnicalTag(_ word: String) -> Bool {
        technicalTags.contains(word) || tags(for: word) != nil || matches(technicalTag, word)
    }

    private static func parseTags(in text: String, allowsGroups: Bool = true) -> Tags {
        let tokens = tagParts(in: text)
        var result = Tags(allRecognized: !tokens.isEmpty)
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            if token == "zh", let combined = tags(for: "zh-" + next) {
                result.merge(combined)
                index += 2
                continue
            }
            if token == "track", matches(trackNumber, next) {
                index += 2
                continue
            }
            index += 1
            if let known = tags(for: token) {
                result.merge(known)
            } else if matches(trackTag, token) {
                continue
            } else if allowsGroups, token.count > 2, token.first == "[" || token.first == "(" {
                let content = String(token.dropFirst().dropLast())
                if isRecognizedGroup(content, parenthesized: token.first == "(") {
                    var group = parseTags(in: content, allowsGroups: false)
                    group.allRecognized = true
                    result.merge(group)
                } else {
                    result.allRecognized = false
                }
            } else {
                result.allRecognized = false
            }
        }
        return result
    }
}
