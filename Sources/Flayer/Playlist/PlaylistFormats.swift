import Foundation

// MARK: - Playlist formats

/// Playlist container formats. Mirrors the handlers classic players ship for
/// UrlList/ (ASX samples) plus its playlist filters (M3U/M3U8, PLS, WPL, XSPF).
public enum PlaylistFormat: String, CaseIterable, Codable, Sendable {
    case m3u
    case m3u8
    case pls
    case asx
    case wpl
    case xspf

    /// Extensions recognized as playlist containers (lowercase).
    public static let fileExtensions: Set<String> = [
        "m3u", "m3u8", "pls", "asx", "wax", "wvx", "wpl", "xspf"
    ]

    public init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "m3u": self = .m3u
        case "m3u8": self = .m3u8
        case "pls": self = .pls
        case "asx", "wax", "wvx": self = .asx
        case "wpl": self = .wpl
        case "xspf": self = .xspf
        default: return nil
        }
    }

    /// File extension used when exporting.
    public var fileExtension: String {
        switch self {
        case .m3u: return "m3u"
        case .m3u8: return "m3u8"
        case .pls: return "pls"
        case .asx: return "asx"
        case .wpl: return "wpl"
        case .xspf: return "xspf"
        }
    }

    public var displayName: String {
        switch self {
        case .m3u: return "M3U Playlist"
        case .m3u8: return "M3U8 Playlist"
        case .pls: return "PLS Playlist"
        case .asx: return "ASX Playlist"
        case .wpl: return "WPL Playlist"
        case .xspf: return "XSPF Playlist"
        }
    }
}

/// One parsed playlist entry.
public struct PlaylistEntry: Equatable, Sendable {
    public var source: MediaSource
    /// Duration announced by the playlist (#EXTINF), seconds. Nil if unknown.
    public var duration: Double?

    public init(source: MediaSource, duration: Double? = nil) {
        self.source = source
        self.duration = duration
    }
}

public enum PlaylistError: LocalizedError {
    case unreadable(URL)
    case unsupportedFormat(String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let url): return "Cannot read playlist " + url.lastPathComponent
        case .unsupportedFormat(let ext): return "Unsupported playlist format: " + ext
        case .malformed(let reason): return "Malformed playlist: " + reason
        }
    }
}

// MARK: - Codec

/// Parses and writes classic-style playlist files.
public enum PlaylistCodec {
    /// True if the URL has a playlist extension classic players can open.
    public static func isPlaylistFile(_ url: URL) -> Bool {
        PlaylistFormat.fileExtensions.contains(url.pathExtension.lowercased())
    }

    public static func format(for url: URL) -> PlaylistFormat? {
        PlaylistFormat(fileExtension: url.pathExtension)
    }

    // MARK: Read

    public static func parse(url: URL) throws -> [PlaylistEntry] {
        try parse(url: url, shareCodeLine: nil)
    }

    /// Only the launch path asks for separate codes. They never enter MediaSource or a stored playlist.
    static func parse(url: URL, shareCodeLine: ((Int, String) -> Void)?) throws -> [PlaylistEntry] {
        guard let data = try? Data(contentsOf: url) else { throw PlaylistError.unreadable(url) }
        if let shareCodeLine, url.isFileURL, let format = format(for: url), format == .m3u || format == .m3u8 {
            return parseM3U(ClassicText.decodeText(data: data), sourceURL: url, shareCodeLine: shareCodeLine)
        }
        return try parse(data: data, sourceURL: url)
    }

    public static func parse(data: Data, sourceURL: URL?) throws -> [PlaylistEntry] {
        let text = ClassicText.decodeText(data: data)
        return try parse(text: text, sourceURL: sourceURL, format: sourceURL.flatMap(format(for:)))
    }

    public static func parse(text: String, sourceURL: URL?, format: PlaylistFormat?) throws -> [PlaylistEntry] {
        let resolvedFormat = format ?? detectFormat(text: text, fileExtension: sourceURL?.pathExtension)
        guard let resolvedFormat else { throw PlaylistError.unsupportedFormat(sourceURL?.pathExtension ?? "?") }
        switch resolvedFormat {
        case .m3u, .m3u8:
            return parseM3U(text, sourceURL: sourceURL)
        case .pls:
            return parsePLS(text, sourceURL: sourceURL)
        case .asx:
            return parseASX(text, sourceURL: sourceURL)
        case .wpl:
            return parseWPL(text, sourceURL: sourceURL)
        case .xspf:
            return parseXSPF(text, sourceURL: sourceURL)
        }
    }

    public static func detectFormat(text: String, fileExtension: String? = nil) -> PlaylistFormat? {
        if let fileExtension, let format = PlaylistFormat(fileExtension: fileExtension) { return format }
        let trimmed = String(text.drop(while: { $0 == "\u{FEFF}" || $0.isWhitespace }))
        if trimmed.hasPrefix("#EXTM3U") || trimmed.hasPrefix("#EXTINF") {
            // UTF-8 BOM or non-ASCII payload indicates the M3U8 (UTF-8) variant.
            let nonASCII = text.unicodeScalars.contains { $0.value > 127 }
            return nonASCII ? .m3u8 : .m3u
        }
        if trimmed.lowercased().hasPrefix("[playlist]") { return .pls }
        let head = String(trimmed.prefix(4096)).lowercased()
        if head.contains("<asx") || head.contains("<entry") { return .asx }
        if head.contains("<wpl") { return .wpl }
        if head.contains("<playlist") && head.contains("xspf") { return .xspf }
        return nil
    }

    // MARK: M3U / M3U8

    private static func parseM3U(_ rawText: String, sourceURL: URL?,
                                 shareCodeLine: ((Int, String) -> Void)? = nil) -> [PlaylistEntry] {
        let text = rawText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // A real HLS media/master playlist is itself a single streamable item,
        // not a list of media files (classic players forward it to the HLS demuxer).
        let isHLS = text.contains("#EXT-X-TARGETDURATION") || text.contains("#EXT-X-MEDIA-SEQUENCE")
            || text.contains("#EXT-X-STREAM-INF") || text.contains("#EXT-X-PLAYLIST-TYPE")
            || text.contains("#EXT-X-ENDLIST") || text.contains("#EXT-X-KEY")
        if isHLS, let sourceURL {
            return [PlaylistEntry(source: MediaSource(url: sourceURL, kind: .file))]
        }

        var entries: [PlaylistEntry] = []
        var pendingTitle: String?
        var pendingDuration: Double?
        var pendingUserAgent: String?
        var pendingReferer: String?
        var pendingHeaders: [String: String] = [:]

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF:") {
                let body = String(line.dropFirst("#EXTINF:".count))
                if let comma = body.firstIndex(of: ",") {
                    pendingDuration = Double(body[..<comma].trimmingCharacters(in: .whitespaces))
                    pendingTitle = String(body[body.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    pendingDuration = Double(body.trimmingCharacters(in: .whitespaces))
                }
            } else if line.hasPrefix("#EXTVLCOPT:") {
                let opt = String(line.dropFirst("#EXTVLCOPT:".count))
                guard let eq = opt.firstIndex(of: "=") else { continue }
                let key = opt[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(opt[opt.index(after: eq)...])
                switch key {
                case "http-user-agent": pendingUserAgent = value
                case "http-referrer", "http-referer": pendingReferer = value
                case "http-header": pendingHeaders.merge(parseHeaderLine(value)) { _, new in new }
                default: break
                }
            } else if line.hasPrefix("#") {
                continue
            } else {
                // Every location consumes these options, including a row declined by the hand-off guard.
                defer {
                    pendingTitle = nil
                    pendingDuration = nil
                    pendingUserAgent = nil
                    pendingReferer = nil
                    pendingHeaders = [:]
                }
                guard var source = makeSource(line, sourceURL: sourceURL) else { continue }
                if let pendingTitle, !pendingTitle.isEmpty { source.title = ClassicText.resolve(pendingTitle) }
                if let pendingUserAgent { source.userAgent = pendingUserAgent }
                if let pendingReferer { source.referer = pendingReferer }
                if !pendingHeaders.isEmpty { source.headers.merge(pendingHeaders) { _, new in new } }
                if let shareCodeLine, !source.url.isFileURL, source.url.host?.lowercased() == HandoffRecogniser.shareHost,
                   index + 1 < lines.count {
                    let next = String(lines[index + 1])
                    if HandoffRecogniser.isExtractionCodeLine(next) { shareCodeLine(entries.count, next) }
                }
                entries.append(PlaylistEntry(source: source, duration: pendingDuration))
            }
        }
        return entries
    }

    // MARK: PLS

    private static func parsePLS(_ text: String, sourceURL: URL?) -> [PlaylistEntry] {
        var files: [Int: String] = [:]
        var titles: [Int: String] = [:]
        var lengths: [Int: Double] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") || line.hasPrefix("#") || line.hasPrefix("[") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if key.hasPrefix("file"), let index = Int(key.dropFirst(4)) { files[index] = value }
            else if key.hasPrefix("title"), let index = Int(key.dropFirst(5)) { titles[index] = ClassicText.resolve(value) }
            else if key.hasPrefix("length"), let index = Int(key.dropFirst(6)) { lengths[index] = Double(value) }
        }
        return files.keys.sorted().compactMap { index in
            guard let location = files[index], var source = makeSource(location, sourceURL: sourceURL) else { return nil }
            if let title = titles[index], !title.isEmpty { source.title = title }
            var duration = lengths[index]
            if let value = duration, value < 0 { duration = nil }
            return PlaylistEntry(source: source, duration: duration)
        }
    }

    // MARK: ASX (also WAX/WVX)

    /// Evaluates the classic ASX localization preprocessor:
    /// lines guarded by #if<CodePage==N> / #else / #endif where N is CP949,
    /// CP932, CP936, CP950 or 0 (English, the fallback).
    private static func stripPreprocessor(_ text: String) -> String {
        struct IfFrame {
            var parentActive: Bool
            var condition: Bool
        }
        let preferred = ClassicText.languageCodepage()
        var stack: [IfFrame] = []
        var active = true
        var output: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("#if") {
                let condition = evaluatePreprocessorCondition(trimmed, preferred: preferred)
                stack.append(IfFrame(parentActive: active, condition: condition))
                active = active && condition
                continue
            }
            if lower.hasPrefix("#else") {
                if let frame = stack.popLast() {
                    active = frame.parentActive && !frame.condition
                    stack.append(frame)
                }
                continue
            }
            if lower.hasPrefix("#endif") {
                if let frame = stack.popLast() { active = frame.parentActive }
                continue
            }
            if lower.hasPrefix("#define") || lower.hasPrefix("#include") { continue }
            if active { output.append(line) }
        }
        return output.joined(separator: "\n")
    }

    private static func evaluatePreprocessorCondition(_ line: String, preferred: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: "#if\\s*<\\s*CodePage\\s*==\\s*(\\d+)\\s*>",
                                                   options: [.caseInsensitive]) else { return true }
        let nsLine = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else {
            return true
        }
        let codePage = nsLine.substring(with: match.range(at: 1))
        if codePage == preferred { return true }
        // English (CP0) is the fallback block when the current UI language has
        // no dedicated codepage block.
        return codePage == "0" && equivalentCodepageMissing(preferred)
    }

    /// True when the preferred language uses a codepage the ASX may not define
    /// (we only resolve the classic blocks 949/932/936/950/0 explicitly).
    private static func equivalentCodepageMissing(_ preferred: String) -> Bool {
        !["949", "932", "936", "950"].contains(preferred)
    }

    private static func parseASX(_ rawText: String, sourceURL: URL?) -> [PlaylistEntry] {
        let text = stripPreprocessor(rawText)
        var entries: [PlaylistEntry] = []
        let blocks = regexCaptures(pattern: "<ENTRY\\b[^>]*>([\\s\\S]*?)</ENTRY>", in: text, options: [.caseInsensitive])
        if blocks.isEmpty {
            // Degenerate ASX: collect every HREF.
            for ref in regexCaptures(pattern: "<REF\\b[^>]*HREF\\s*=\\s*[\"']([^\"']+)[\"']", in: text, options: [.caseInsensitive]) {
                if var source = makeSource(ref, sourceURL: sourceURL) {
                    source.kind = source.url.isFileURL ? .file : .url
                    entries.append(PlaylistEntry(source: source))
                }
            }
            return entries
        }
        for block in blocks {
            guard let href = firstCapture(pattern: "<REF\\b[^>]*HREF\\s*=\\s*[\"']([^\"']+)[\"']", in: block, options: [.caseInsensitive]),
                  var source = makeSource(href, sourceURL: sourceURL) else { continue }
            if let title = firstCapture(pattern: "<TITLE[^>]*>([\\s\\S]*?)</TITLE>", in: block, options: [.caseInsensitive]) {
                let resolved = ClassicText.stripHTMLTags(ClassicText.resolve(title))
                if !resolved.isEmpty { source.title = resolved }
            }
            var duration: Double?
            if let value = firstCapture(pattern: "<DURATION[^>]*VALUE\\s*=\\s*[\"']([^\"']+)[\"']", in: block, options: [.caseInsensitive]) {
                duration = parseClockDuration(value)
            }
            source.kind = source.url.isFileURL ? .file : .url
            entries.append(PlaylistEntry(source: source, duration: duration))
        }
        return entries
    }

    // MARK: WPL

    private static func parseWPL(_ rawText: String, sourceURL: URL?) -> [PlaylistEntry] {
        let text = stripPreprocessor(rawText)
        var entries: [PlaylistEntry] = []
        let tags = regexCaptures(pattern: "<media\\b[^>]*>", in: text, options: [.caseInsensitive])
        for tag in tags {
            guard let src = firstCapture(pattern: "src\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive]),
                  var source = makeSource(src, sourceURL: sourceURL) else { continue }
            if let title = firstCapture(pattern: "title\\s*=\\s*[\"']([^\"']*)[\"']", in: tag, options: [.caseInsensitive]), !title.isEmpty {
                source.title = ClassicText.decodeHTMLEntities(title)
            }
            source.kind = source.url.isFileURL ? .file : .url
            entries.append(PlaylistEntry(source: source))
        }
        return entries
    }

    // MARK: XSPF

    private static func parseXSPF(_ rawText: String, sourceURL: URL?) -> [PlaylistEntry] {
        let text = stripPreprocessor(rawText)
        var entries: [PlaylistEntry] = []
        let tracks = regexCaptures(pattern: "<track\\b[^>]*>([\\s\\S]*?)</track>", in: text, options: [.caseInsensitive])
        for track in tracks {
            guard let location = firstCapture(pattern: "<location[^>]*>([\\s\\S]*?)</location>", in: track, options: [.caseInsensitive]) else { continue }
            let decoded = ClassicText.decodeHTMLEntities(location).trimmingCharacters(in: .whitespacesAndNewlines)
            guard var source = makeSource(decoded, sourceURL: sourceURL) else { continue }
            if let title = firstCapture(pattern: "<title[^>]*>([\\s\\S]*?)</title>", in: track, options: [.caseInsensitive]) {
                let resolved = ClassicText.decodeHTMLEntities(title).trimmingCharacters(in: .whitespacesAndNewlines)
                if !resolved.isEmpty { source.title = resolved }
            }
            var duration: Double?
            if let millis = firstCapture(pattern: "<duration[^>]*>(\\d+)</duration>", in: track, options: [.caseInsensitive]),
               let value = Double(millis) {
                duration = value / 1000
            }
            source.kind = source.url.isFileURL ? .file : .url
            entries.append(PlaylistEntry(source: source, duration: duration))
        }
        return entries
    }

    // MARK: Write

    public static func export(items: [MediaSource], format: PlaylistFormat) -> String {
        switch format {
        case .m3u, .m3u8:
            var lines = ["#EXTM3U"]
            for item in items {
                lines.append("#EXTINF:-1," + ClassicText.resolve(item.displayTitle))
                if let userAgent = item.userAgent, !userAgent.isEmpty { lines.append("#EXTVLCOPT:http-user-agent=" + userAgent) }
                if let referer = item.referer, !referer.isEmpty { lines.append("#EXTVLCOPT:http-referrer=" + referer) }
                for (key, value) in item.headers.sorted(by: { $0.key < $1.key }) {
                    lines.append("#EXTVLCOPT:http-header=" + key + ": " + value)
                }
                lines.append(exportLocation(item.url))
            }
            return lines.joined(separator: "\n") + "\n"
        case .pls:
            var lines = ["[playlist]", "NumberOfEntries=\(items.count)"]
            for (index, item) in items.enumerated() {
                let number = index + 1
                lines.append("File\(number)=" + exportLocation(item.url))
                lines.append("Title\(number)=" + ClassicText.resolve(item.displayTitle))
                lines.append("Length\(number)=-1")
            }
            return lines.joined(separator: "\n") + "\n"
        case .asx:
            var lines = ["<asx version=\"3.0\">"]
            for item in items {
                lines.append("<ENTRY>")
                lines.append("  <REF HREF=\"" + xmlEscape(exportLocation(item.url)) + "\"/>")
                lines.append("  <TITLE>" + xmlEscape(ClassicText.resolve(item.displayTitle)) + "</TITLE>")
                lines.append("</ENTRY>")
            }
            lines.append("</asx>")
            return lines.joined(separator: "\n") + "\n"
        case .wpl:
            var lines = ["<?wpl version=\"1.0\"?>", "<wpl>", "<body>", "<seq>"]
            for item in items {
                let title = xmlEscape(ClassicText.resolve(item.displayTitle))
                lines.append("<media src=\"" + xmlEscape(exportLocation(item.url)) + "\" title=\"" + title + "\"/>")
            }
            lines.append("</seq>")
            lines.append("</body>")
            lines.append("</wpl>")
            return lines.joined(separator: "\n") + "\n"
        case .xspf:
            var lines = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>", "<playlist version=\"1\" xmlns=\"http://xspf.org/ns/0/\">", "  <trackList>"]
            for item in items {
                lines.append("    <track>")
                lines.append("      <location>" + xmlEscape(exportLocation(item.url)) + "</location>")
                lines.append("      <title>" + xmlEscape(ClassicText.resolve(item.displayTitle)) + "</title>")
                lines.append("    </track>")
            }
            lines.append("  </trackList>")
            lines.append("</playlist>")
            return lines.joined(separator: "\n") + "\n"
        }
    }

    public static func write(items: [MediaSource], to url: URL, format: PlaylistFormat? = nil) throws {
        let resolvedFormat = format ?? self.format(for: url) ?? .m3u8
        let text = export(items: items, format: resolvedFormat)
        guard let data = text.data(using: .utf8) else { throw PlaylistError.malformed("encoding") }
        try data.write(to: url, options: .atomic)
    }

    // MARK: Helpers

    /// Builds a MediaSource from a playlist location (URL, absolute path,
    /// relative path or Windows path in a Windows-authored playlist).
    /// A magnet link and a `.torrent` file are never a playlist source: the hand-off takes them (see `PlaylistHandoffGuard`).
    public static func makeSource(_ location: String, sourceURL: URL?) -> MediaSource? {
        guard !PlaylistHandoffGuard.isRecognised(location: location),
              let source = makeUnguardedSource(location, sourceURL: sourceURL),
              !PlaylistHandoffGuard.isRecognised(source.url) else { return nil }
        return source
    }

    private static func makeUnguardedSource(_ location: String, sourceURL: URL?) -> MediaSource? {
        var text = ClassicText.resolve(location).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("://") {
            if let url = URL(string: text), url.scheme != nil {
                var source = MediaSource(url: url, kind: .url)
                source.title = url.lastPathComponent
                return source
            }
            return nil
        }
        if text.lowercased().hasPrefix("file:") {
            if let url = URL(string: text) {
                return MediaSource(url: url, kind: .file)
            }
        }
        text = text.replacingOccurrences(of: "\\", with: "/")
        if text.count >= 3, text[text.index(text.startIndex, offsetBy: 1)] == ":" {
            // Windows drive letter (e.g. C:/Media/movie.mkv). Best effort mapping.
            let drive = text.prefix(1).uppercased()
            let path = "/Volumes/" + drive + String(text.dropFirst(2))
            return MediaSource(url: URL(fileURLWithPath: path))
        }
        let expanded = (text as NSString).expandingTildeInPath
        let fileURL: URL
        if expanded.hasPrefix("/") {
            fileURL = URL(fileURLWithPath: expanded)
        } else if let sourceURL {
            fileURL = sourceURL.deletingLastPathComponent().appendingPathComponent(expanded)
        } else {
            fileURL = URL(fileURLWithPath: expanded)
        }
        let standardized = fileURL.standardizedFileURL
        var source = MediaSource(url: standardized)
        source.title = standardized.deletingPathExtension().lastPathComponent
        return source
    }

    public static func exportLocation(_ url: URL) -> String {
        if url.isFileURL { return url.path }
        return url.absoluteString
    }

    public static func parseClockDuration(_ value: String) -> Double? {
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        if parts.count == 1 { return Double(parts[0]) }
        var seconds = 0.0
        for part in parts { seconds = seconds * 60 + (Double(part) ?? 0) }
        return seconds
    }

    private static func parseHeaderLine(_ line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces)
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return [:] }
        return [key: value]
    }

    private static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func regexCaptures(pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let capture = Range(match.range(at: 1), in: text) else {
                guard let full = Range(match.range, in: text) else { return nil }
                return String(text[full])
            }
            return String(text[capture])
        }
    }

    private static func firstCapture(pattern: String, in text: String, options: NSRegularExpression.Options = []) -> String? {
        regexCaptures(pattern: pattern, in: text, options: options).first
    }
}
