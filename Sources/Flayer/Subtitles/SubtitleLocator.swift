import Foundation

/// Finds external subtitle files that belong to a media file, mirroring
/// Classic "load subtitle next to the media" behavior including language
/// suffixes (movie.en.srt, movie.ko.srt, movie.eng.forced.srt) and the
/// Subs/Subtitles companion folders.
public enum SubtitleLocator {
    /// Extensions treated as external subtitles.
    public static let supportedExtensions = SubtitleFormat.fileExtensions

    public struct Candidate: Equatable, Sendable {
        public var url: URL
        public var score: Int
        /// ISO 639-1-ish language code detected from the file name, if any.
        public var language: String?

        public init(url: URL, score: Int, language: String? = nil) {
            self.url = url
            self.score = score
            self.language = language
        }
    }

    /// Language names/codes used by release groups and classic subtitle
    /// suffix recognition; keys are lowercase tokens found in file names.
    private static let languageTokens: [String: String] = [
        "en": "en", "eng": "en", "english": "en",
        "ko": "ko", "kor": "ko", "korean": "ko",
        "ja": "ja", "jpn": "ja", "japanese": "ja",
        "zh": "zh", "chi": "zh", "zho": "zh", "chs": "zh", "cht": "zh", "chinese": "zh",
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

    /// Files that look like subtitles for the given media file, best first.
    public static func candidates(for mediaURL: URL, settings: SubtitleSettings) -> [URL] {
        let preferred = Locale.current.language.languageCode?.identifier ?? ""
        return candidatesWithInfo(for: mediaURL, preferredLanguage: preferred).map(\.url)
    }

    /// Ranked candidates with score + detected language.
    public static func candidatesWithInfo(for mediaURL: URL, preferredLanguage: String = "") -> [Candidate] {
        let base = mediaURL.deletingPathExtension().lastPathComponent
        let lowerPreferred = normalizeLanguage(preferredLanguage)
        var candidates: [Candidate] = []
        for directory in searchDirectories(for: mediaURL) {
            guard let entries = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                             includingPropertiesForKeys: [.isRegularFileKey],
                                                                             options: [.skipsHiddenFiles]) else { continue }
            for file in entries {
                let ext = file.pathExtension.lowercased()
                guard supportedExtensions.contains(ext), !PlaylistCodec.isPlaylistFile(file) else { continue }
                let name = file.deletingPathExtension().lastPathComponent
                guard let scored = score(name: name, base: base) else { continue }
                var language = languageToken(in: name, base: base)
                if language == nil, let detected = languageToken(in: ext, base: "") { language = detected }
                var score = scored
                if let language, !lowerPreferred.isEmpty, language == lowerPreferred { score += 25 }
                candidates.append(Candidate(url: file, score: score, language: language))
            }
        }
        return candidates.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
        }
    }

    /// Best single external subtitle for auto-loading.
    public static func bestMatch(for mediaURL: URL, preferredLanguage: String = "") -> URL? {
        candidatesWithInfo(for: mediaURL, preferredLanguage: preferredLanguage).first?.url
    }

    /// Language tag (ISO 639-1) for a subtitle next to the given media file.
    public static func language(fromSubtitle url: URL, relativeTo mediaURL: URL) -> String? {
        let base = mediaURL.deletingPathExtension().lastPathComponent
        let name = url.deletingPathExtension().lastPathComponent
        return languageToken(in: name, base: base)
    }

    /// Detects the language token in a subtitle file name.
    public static func languageToken(in name: String, base: String) -> String? {
        var tokens: [String] = []
        if name.hasPrefix(base) {
            let remainder = String(name.dropFirst(base.count))
            tokens = remainder.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0 == " " }).map { String($0).lowercased() }
        }
        let fallback = name.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0 == " " }).map { String($0).lowercased() }
        for token in (tokens + fallback).reversed() {
            if let language = languageTokens[token] { return language }
        }
        return nil
    }

    // MARK: Private

    private static func normalizeLanguage(_ code: String) -> String {
        let lower = code.lowercased()
        if let dash = lower.firstIndex(of: "-") { return String(lower[..<dash]) }
        return languageTokens[lower] ?? lower
    }

    private static func score(name: String, base: String) -> Int? {
        let lowerName = name.lowercased()
        let lowerBase = base.lowercased()
        if lowerName == lowerBase { return 100 }
        if lowerName.hasPrefix(lowerBase) {
            let remainder = String(lowerName.dropFirst(lowerBase.count))
            if remainder.hasPrefix(".") || remainder.hasPrefix("_") || remainder.hasPrefix("-") || remainder.hasPrefix(" ") {
                return 90
            }
            return 75
        }
        if lowerName.contains(lowerBase) { return 55 }
        return nil
    }

    private static func searchDirectories(for mediaURL: URL) -> [URL] {
        let directory = mediaURL.deletingLastPathComponent()
        var directories = [directory]
        for companion in ["Subs", "Subtitles", "subs", "subtitles", "Sub", "sub"] {
            let url = directory.appendingPathComponent(companion, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                directories.append(url)
            }
        }
        return directories
    }
}
