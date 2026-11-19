import Foundation

/// The one place that takes an address out of pasted text. A share button copies a sentence, not an
/// address: a title in brackets, a few words, the address, hashtags, a trailing code. Every entry
/// point that accepts an address from text (open-URL sheet, live sheet, live browser address bar,
/// clipboard, dropped text, flayer:// links, command line) goes through `LinkExtractor`.
///
/// Pure and bounded: one linear scan over at most `scanLimit` characters, no regular expressions, no
/// network. The result passes `LiveURLPolicy.validatedURL`.
public enum LinkExtractor {
    public enum Result: Equatable, Sendable {
        /// The first http/https address in the text, cleaned.
        case address(URL)
        /// The text holds no http/https address.
        case noAddress
        /// An address was found, but it is not acceptable (private host, credentials, control characters).
        case rejected(LiveResolverError)

        public var url: URL? { if case .address(let url) = self { return url }; return nil }
    }

    /// Characters examined; the rest of a hostile paste is ignored.
    public static let scanLimit = 65_536
    /// Candidates tried before giving up (each one that fails validation counts).
    static let candidateLimit = 32
    /// The longest address kept, in UTF-8 bytes; `LiveURLPolicy.validatedURL` allows the same.
    static let addressLimit = 16_384

    public static func extract(from text: String) -> Result {
        let scalars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(scanLimit))
        var index = 0, tried = 0
        while index < scalars.count, tried < candidateLimit {
            guard let candidate = nextCandidate(in: scalars, from: index) else { break }
            index = max(candidate.end, index + 1)
            tried += 1
            let raw = String(String.UnicodeScalarView(scalars[candidate.start..<candidate.end]))
            switch clean(text: raw, hasScheme: candidate.hasScheme) {
            case .success(let url): return .address(url)
            // "http://" followed by nothing usable is not an address; keep looking.
            case .failure(.invalidURL): continue
            // The first real address decides: a refused one (private host, credentials) is not skipped.
            case .failure(let error): return .rejected(error)
            }
        }
        return .noAddress
    }

    /// `extract(from:)` for callers that only need the address.
    public static func url(in text: String) -> URL? { extract(from: text).url }

    /// What an entry point does with pasted text: `address` is the cleaned http(s) address, `refused` an address that is
    /// not acceptable, `other` text that is not an http(s) address at all (a path, an rtsp:// or ftp:// address, a
    /// sentence without an address), which the entry point handles as it always did.
    public enum Target: Equatable, Sendable {
        case address(URL)
        case refused(LiveResolverError)
        case other

        public var addressURL: URL? { if case .address(let url) = self { return url }; return nil }
    }

    /// Text that carries http(s) addresses, or the address of a known platform without its scheme, is extracted; a path
    /// or an address of another scheme is left alone.
    public static func target(of text: String) -> Target {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !(trimmed.hasPrefix("/") || trimmed.hasPrefix("~")) else { return .other }
        if let scheme = leadingScheme(of: trimmed), !["http", "https"].contains(scheme) { return .other }
        switch extract(from: trimmed) {
        case .address(let url): return .address(url)
        case .rejected(let error): return .refused(error)
        case .noAddress: return .other
        }
    }

    /// Whether `text` reads as a place to open (a path, or an address with a scheme) rather than a sentence.
    public static func looksLikeLocation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://") || trimmed.lowercased().hasPrefix("file:")
    }

    // MARK: Scanning

    struct Candidate {
        let start: Int
        var end: Int
        let hasScheme: Bool
    }

    private static func leadingScheme(of text: String) -> String? {
        guard let range = text.range(of: "://"), range.lowerBound > text.startIndex else { return nil }
        let name = text[..<range.lowerBound]
        guard name.count <= 16, let first = name.unicodeScalars.first, isASCIILetter(first),
              name.unicodeScalars.allSatisfy({ isASCIILetter($0) || isASCIIDigit($0) || "+-.".unicodeScalars.contains($0) }) else { return nil }
        return name.lowercased()
    }

    /// The earliest address start at or after `from`: "http://", "https://", or a known platform host
    /// followed by a path. Returns the end of the address by the continuation rules.
    static func nextCandidate(in s: [Unicode.Scalar], from: Int) -> Candidate? {
        var i = from
        while i < s.count {
            let c = s[i]
            if isASCIILetter(c) {
                // A scheme must not start inside a longer word ("xhttp://" is not an address).
                let previousIsHostChar = i > 0 && isHostCharacter(s[i - 1])
                if !previousIsHostChar, let schemeLength = schemeLength(at: i, in: s) {
                    let start = i
                    return Candidate(start: start, end: scanAddress(in: s, from: start + schemeLength, hasScheme: true, start: start), hasScheme: true)
                }
                // Scheme-less: a run of host characters that is a known platform domain, followed by "/".
                if !previousIsHostChar {
                    var j = i
                    while j < s.count, isHostCharacter(s[j]) { j += 1 }
                    if j < s.count, s[j] == "/" {
                        let host = String(String.UnicodeScalarView(s[i..<j])).lowercased()
                        if LinkPlatforms.isKnownHost(host) {
                            return Candidate(start: i, end: scanAddress(in: s, from: j, hasScheme: false, start: i), hasScheme: false)
                        }
                    }
                    i = max(j, i + 1)
                    continue
                }
            }
            i += 1
        }
        return nil
    }

    /// Length of "http://" or "https://" at `index` (case-insensitive), else nil.
    private static func schemeLength(at index: Int, in s: [Unicode.Scalar]) -> Int? {
        func matches(_ text: String) -> Bool {
            let pattern = Array(text.unicodeScalars)
            guard index + pattern.count <= s.count else { return false }
            for k in 0..<pattern.count where lowercased(s[index + k]) != pattern[k] { return false }
            return true
        }
        if matches("https://") { return 8 }
        if matches("http://") { return 7 }
        return nil
    }

    /// Scans from `from` (just after the scheme, or at the first "/" of a scheme-less address) to where the
    /// address cannot continue, and returns that index. The cut is already free of trailing punctuation.
    private static func scanAddress(in s: [Unicode.Scalar], from: Int, hasScheme: Bool, start: Int) -> Int {
        // An address that is the whole input, on a site that is not a known platform, keeps CJK path text
        // (a file name on a server); inside prose the first CJK character ends it.
        let wholeInput = start == 0 && !s.contains(where: { isWhitespace($0) })
        var host = ""
        var k = from
        if hasScheme { var j = from; while j < s.count, isHostCharacter(s[j]) { j += 1 }; host = String(String.UnicodeScalarView(s[from..<j])).lowercased(); k = j }
        else { host = String(String.UnicodeScalarView(s[start..<from])).lowercased() }
        let lenient = wholeInput && !LinkPlatforms.isKnownHost(host) && !s.contains(where: { isCJKPunctuation($0) })
        var i = k
        var round = 0, square = 0, curly = 0
        while i < s.count {
            let c = s[i]
            if isWhitespace(c) { break }
            if c.value < 0x80 {
                if !isURLContinuation(c) { break }
                switch c {
                case "(": round += 1
                case "[": square += 1
                case "{": curly += 1
                case ")": if round == 0 { return trimEnd(s, start, i) }; round -= 1
                case "]": if square == 0 { return trimEnd(s, start, i) }; square -= 1
                case "}": if curly == 0 { return trimEnd(s, start, i) }; curly -= 1
                default: break
                }
            } else {
                if isCJKOrFullWidth(c) && !(lenient && isCJKLetter(c)) { break }
                if isOtherBreak(c) { break }
            }
            i += 1
            if i - start > addressLimit { return trimEnd(s, start, start + addressLimit) }
        }
        return trimEnd(s, start, i)
    }

    /// Drops trailing characters that end a sentence rather than an address.
    private static func trimEnd(_ s: [Unicode.Scalar], _ start: Int, _ end: Int) -> Int {
        var e = end
        let trailing: Set<Unicode.Scalar> = [".", ",", ";", ":", "!", "?", "*", "~"]
        while e > start, trailing.contains(s[e - 1]) { e -= 1 }
        return e
    }

    // MARK: Cleaning

    static func clean(text raw: String, hasScheme: Bool) -> Swift.Result<URL, LiveResolverError> {
        var text = raw
        if !hasScheme { text = "https://" + text }
        text = percentEncodeNonASCII(text)
        guard var components = URLComponents(string: text), let host = components.host, !host.isEmpty else { return .failure(.invalidURL) }
        components.scheme = components.scheme?.lowercased()
        components.host = host.lowercased()
        if LinkPlatforms.isKnownHost(host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))) {
            components.percentEncodedQuery = LinkTrackingFilter.filtered(query: components.percentEncodedQuery, host: host.lowercased())
        }
        guard let url = components.url else { return .failure(.invalidURL) }
        do { return .success(try LiveURLPolicy.validatedURL(url.absoluteString)) }
        catch let error as LiveResolverError { return .failure(error) }
        catch { return .failure(.invalidURL) }
    }

    private static func percentEncodeNonASCII(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value >= 0x80 }) else { return text }
        var out = ""
        for scalar in text.unicodeScalars {
            if scalar.value < 0x80 { out.unicodeScalars.append(scalar) }
            else { for byte in String(scalar).utf8 { out += String(format: "%%%02X", byte) } }
        }
        return out
    }

    // MARK: Character classes

    static func isASCII(_ c: Unicode.Scalar) -> Bool { c.value < 0x80 }
    static func isASCIILetter(_ c: Unicode.Scalar) -> Bool { (0x41...0x5A).contains(c.value) || (0x61...0x7A).contains(c.value) }
    static func isASCIIDigit(_ c: Unicode.Scalar) -> Bool { (0x30...0x39).contains(c.value) }
    static func lowercased(_ c: Unicode.Scalar) -> Unicode.Scalar {
        (0x41...0x5A).contains(c.value) ? Unicode.Scalar(c.value + 32)! : c
    }
    static func isHostCharacter(_ c: Unicode.Scalar) -> Bool { isASCIILetter(c) || isASCIIDigit(c) || c == "." || c == "-" }
    static func isWhitespace(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0B}" || c == "\u{0C}" || c == "\u{A0}" || c == "\u{2028}" || c == "\u{2029}"
            || (0x2000...0x200B).contains(c.value) || c.value == 0x3000 || c.value == 0x0085
    }
    /// ASCII characters that may continue an address; quotes, angle brackets, backslash, caret, backtick,
    /// vertical bar and control characters end it.
    static func isURLContinuation(_ c: Unicode.Scalar) -> Bool {
        guard (0x21...0x7E).contains(c.value) else { return false }
        return !"\"'<>\\^`|".unicodeScalars.contains(c)
    }
    /// Han, kana, hangul, CJK and full-width punctuation, general punctuation and similar.
    static func isCJKOrFullWidth(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (0x2E80...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE4F).contains(v) || (0xFF00...0xFFEF).contains(v) || (0x20000...0x2FA1F).contains(v)
            || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v)
    }
    /// Letters of the CJK blocks (not punctuation): allowed in a server path when the address is the whole input.
    static func isCJKLetter(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (0x3400...0x9FFF).contains(v) || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0x20000...0x2FA1F).contains(v)
    }
    static func isCJKPunctuation(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) || (0x2000...0x206F).contains(v) || (0xFE30...0xFE4F).contains(v)
    }
    /// Other non-ASCII characters that end an address: general punctuation (quotes, ellipsis, dashes), symbols,
    /// emoji, zero-width and formatting characters.
    static func isOtherBreak(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (0x2000...0x2BFF).contains(v) || (0xFE00...0xFE0F).contains(v) || (0x1F000...0x1FAFF).contains(v)
            || v == 0xFEFF || (0x00A1...0x00BF).contains(v) || v == 0x00D7 || v == 0x00F7
    }
}
