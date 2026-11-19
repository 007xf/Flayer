import Foundation

/// The few fields of a Kodi style `.nfo` file that identification needs.
public struct NFOMetadata: Equatable, Sendable {
    public enum Root: String, Sendable { case movie, tvshow, episode, unknown }
    public var root: Root = .unknown
    public var title: String?
    public var originalTitle: String?
    public var showTitle: String?
    public var year: Int?
    public var season: Int?
    public var episode: Int?
    /// `tmdb`, `imdb`, `tvdb`, `bangumi`, `tvmaze` -> id.
    public var providerIDs: [String: String] = [:]

    public var isEmpty: Bool { title == nil && originalTitle == nil && showTitle == nil && year == nil && providerIDs.isEmpty }
}

/// Reads `.nfo` files. The file is local, small and untrusted: size is capped, no external entity or DTD is
/// ever resolved (a document that declares entities is refused), nothing is fetched, and malformed input gives
/// whatever was read before the error, or nil.
public enum NFOReader {
    public static let maximumBytes = 256 * 1024
    private static let maximumFieldLength = 512

    public static func read(at url: URL) -> NFOMetadata? {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maximumBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        return parse(data: data)
    }

    public static func parse(data: Data) -> NFOMetadata? {
        guard !data.isEmpty, data.count <= maximumBytes else { return nil }
        // A DOCTYPE with entity declarations is how external-entity and expansion attacks are written.
        // Kodi files never need them.
        if data.range(of: Data("<!ENTITY".utf8)) != nil || data.range(of: Data("<!entity".utf8)) != nil { return nil }
        let collector = Collector()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = collector
        _ = parser.parse()   // a parse error keeps what was collected before it
        var result = collector.metadata
        if result.isEmpty {
            // Some .nfo files are only a pasted address; read ids from it, fetch nothing.
            let text = String(decoding: data.prefix(4096), as: UTF8.self)
            if let id = firstMatch(in: text, pattern: #"imdb\.com/title/(tt\d{5,10})"#) { result.providerIDs["imdb"] = id }
            if let id = firstMatch(in: text, pattern: #"themoviedb\.org/(?:movie|tv)/(\d{1,10})"#) { result.providerIDs["tmdb"] = id }
            if let id = firstMatch(in: text, pattern: #"thetvdb\.com/\?tab=series&id=(\d{1,10})"#) { result.providerIDs["tvdb"] = id }
        }
        return result.isEmpty ? nil : result
    }

    /// Exact paths where the `.nfo` for a video can be, checked by the caller one by one (never a listing).
    /// `D` is the video's folder, `P` its parent, `G` the grandparent.
    public static func candidatePaths(forVideo video: URL) -> [URL] {
        let directory = video.deletingLastPathComponent()
        let parent = directory.deletingLastPathComponent()
        let grandparent = parent.deletingLastPathComponent()
        let stem = video.deletingPathExtension().lastPathComponent
        return [directory.appendingPathComponent(stem + ".nfo"), directory.appendingPathComponent("movie.nfo"),
                directory.appendingPathComponent("tvshow.nfo"), parent.appendingPathComponent("tvshow.nfo"),
                grandparent.appendingPathComponent("tvshow.nfo")]
    }

    /// Reads the `.nfo` files that exist beside a local video, and lets them override the parsed name:
    /// `tvshow.nfo` for series, `<stem>.nfo` / `movie.nfo` for films and episodes.
    public static func apply(to parsed: ParsedMediaTitle, videoURL: URL,
                             exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> ParsedMediaTitle {
        guard videoURL.isFileURL else { return parsed }
        var result = parsed
        let isSeries = parsed.kind == .episode || parsed.kind == .special || parsed.kind == .seriesFolder
        var show: NFOMetadata?, own: NFOMetadata?
        for url in candidatePaths(forVideo: videoURL) where exists(url) {
            guard let nfo = read(at: url) else { continue }
            let name = url.lastPathComponent
            if name == "tvshow.nfo" { if show == nil { show = nfo } }
            else if own == nil, name != "movie.nfo" || !isSeries { own = nfo }
        }
        if isSeries {
            if let show {
                if let title = show.title ?? show.originalTitle { result.title = title }
                if let year = show.year { result.year = year }
                for (key, value) in show.providerIDs { result.providerIDs[key] = value }
            } else if let own, let showTitle = own.showTitle {
                result.title = showTitle
            }
            if let own {
                if result.season == nil, let season = own.season { result.season = season }
                if result.episode == nil, let episode = own.episode { result.episode = episode }
                if result.episodeTitle == nil, own.root == .episode, let title = own.title { result.episodeTitle = title }
            }
        } else if let own {
            if let title = own.title ?? own.originalTitle { result.title = title }
            if let year = own.year { result.year = year; result.yearCandidate = nil }
            for (key, value) in own.providerIDs { result.providerIDs[key] = value }
        }
        return result
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern), let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private final class Collector: NSObject, XMLParserDelegate {
        var metadata = NFOMetadata()
        private var path: [String] = []
        private var text = ""
        private var uniqueIDType: String?
        private var captured = 0

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            path.append(elementName.lowercased())
            text = ""
            if path.count == 1 {
                switch path[0] {
                case "movie": metadata.root = .movie
                case "tvshow": metadata.root = .tvshow
                case "episodedetails": metadata.root = .episode
                default: parser.abortParsing()
                }
            }
            if path.count == 2, path[1] == "uniqueid" { uniqueIDType = attributeDict["type"]?.lowercased() }
            // A hostile file with a million siblings is cut off long before it matters.
            captured += 1
            if captured > 4000 { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if text.count < NFOReader.maximumFieldLength { text += string }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if text.count < NFOReader.maximumFieldLength { text += String(decoding: CDATABlock, as: UTF8.self) }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            defer { path.removeLast(); text = "" }
            guard path.count == 2 else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            let clipped = String(value.prefix(NFOReader.maximumFieldLength))
            switch path[1] {
            case "title": if metadata.title == nil { metadata.title = clipped }
            case "originaltitle": if metadata.originalTitle == nil { metadata.originalTitle = clipped }
            case "showtitle": if metadata.showTitle == nil { metadata.showTitle = clipped }
            case "year": if metadata.year == nil { metadata.year = Self.year(clipped) }
            case "premiered", "releasedate", "aired": if metadata.year == nil { metadata.year = Self.year(String(clipped.prefix(4))) }
            case "season": metadata.season = Int(clipped)
            case "episode": metadata.episode = Int(clipped)
            case "tmdbid": store("tmdb", clipped)
            case "imdbid", "imdb": store("imdb", clipped)
            case "tvdbid": store("tvdb", clipped)
            case "id": if clipped.hasPrefix("tt") { store("imdb", clipped) } else if metadata.root == .tvshow { store("tvdb", clipped) }
            case "uniqueid":
                if let type = uniqueIDType { store(type == "themoviedb" ? "tmdb" : type, clipped) }
                uniqueIDType = nil
            default: break
            }
        }

        private func store(_ key: String, _ value: String) {
            let allowed = ["tmdb", "imdb", "tvdb", "bangumi", "tvmaze"]
            guard allowed.contains(key), value.count <= 16, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return }
            if metadata.providerIDs[key] == nil { metadata.providerIDs[key] = value.lowercased() }
        }

        private static func year(_ text: String) -> Int? {
            guard let value = Int(text), (1888...2100).contains(value) else { return nil }
            return value
        }
    }
}
