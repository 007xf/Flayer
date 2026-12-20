import Foundation

/// A standards-only reader. These URI constants identify XML namespaces: none is a fetch endpoint.
enum CreatorFeedXML {
    static let atom = "http://www.w3.org/2005/Atom", rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    static let rss1 = "http://purl.org/rss/1.0/", mrss = "http://search.yahoo.com/mrss/"
    static let dc = "http://purl.org/dc/elements/1.1/"
    static func parse(_ data: Data, source: URL) throws -> [CreatorFeedItem] {
        try Task.checkCancellation()
        guard !data.isEmpty else { throw CreatorFeedError.invalidXML }
        guard data.count <= CreatorFeedInput.maxBody else { throw CreatorFeedError.tooLarge }
        // Fail closed BEFORE creating XMLParser (including an empty DOCTYPE and declarations in UTF-16/32).
        // Skip comment/PI tokens in the prolog, not text inside CDATA in a legitimate article.
        let raw = [UInt8](data)
        var i = 0
        let b: [UInt8]
        if raw.starts(with: [0,0,0xFE,0xFF]) || raw.starts(with: [0xFF,0xFE,0,0]) ||
            raw.starts(with: [0,0,0,0x3C]) || raw.starts(with: [0x3C,0,0,0]) {
            let be = raw[0] == 0
            guard let s = String(data: data, encoding: be ? .utf32BigEndian : .utf32LittleEndian) else { throw CreatorFeedError.invalidXML }
            b = Array(s.utf8)
        } else if raw.starts(with: [0xFE,0xFF]) || raw.starts(with: [0xFF,0xFE]) ||
                    raw.starts(with: [0,0x3C]) || raw.starts(with: [0x3C,0]) {
            let be = raw[0] == 0 || raw[0] == 0xFE
            guard let s = String(data: data, encoding: be ? .utf16BigEndian : .utf16LittleEndian) else { throw CreatorFeedError.invalidXML }
            b = Array(s.utf8)
        } else { b = raw }
        if b.starts(with: [0xEF,0xBB,0xBF]) { i = 3 }
        func at(_ pattern: [UInt8]) -> Bool { i + pattern.count <= b.count && b[i..<(i+pattern.count)].elementsEqual(pattern) }
        func skip(_ end: [UInt8]) -> Bool {
            while i + end.count <= b.count { if at(end) { i += end.count; return true }; i += 1 }
            return false
        }
        while i < b.count {
            if [9,10,13,32].contains(b[i]) { i += 1; continue }
            if at([60,63]) { i += 2; guard skip([63,62]) else { throw CreatorFeedError.invalidXML }; continue }
            if at([60,33,45,45]) { i += 4; guard skip([45,45,62]) else { throw CreatorFeedError.invalidXML }; continue }
            guard b[i] == 60, i+1 < b.count, b[i+1] != 33 else { throw CreatorFeedError.invalidXML }
            break
        }
        let delegate = Reader(source), parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        let ok = parser.parse()
        try Task.checkCancellation()
        if let e = delegate.error { throw e }
        guard ok, parser.parserError == nil, delegate.stack.isEmpty else { throw CreatorFeedError.invalidXML }
        guard delegate.validHeader else { throw CreatorFeedError.unsupportedFeed }
        return delegate.items
    }

    private final class Reader: NSObject, XMLParserDelegate {
        struct Node { let tag: String, ns: String; let base: URL? }
        struct Entry {
            var identifier = "", title = "", when: Date?, url: URL?, alternateFallback: URL?, media: URL?, guidURL: URL?
        }
        enum Syntax { case rss, atom, rdf }
        let source: URL
        var syntax: Syntax?, stack: [Node] = [], items: [CreatorFeedItem] = [], seen = Set<String>()
        var validHeader = false, error: CreatorFeedError?, entry: Entry?, entryDepth = 0, entries = 0, nodes = 0
        var capture = "", captureDepth = 0, text = "", textBytes = 0, guidMayLink = false
        let iso = ISO8601DateFormatter(), fractional = ISO8601DateFormatter()
        // A reader belongs to one parse. Never reset a DateFormatter on every item: even
        // assigning the same pattern invalidates its underlying parser on some platforms.
        private lazy var rfc822: [DateFormatter] = [
            "EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm Z", "EEE, d MMM yy HH:mm:ss Z"
        ].map { pattern in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = pattern
            return formatter
        }
        init(_ source: URL) {
            self.source = source; super.init()
            fractional.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        }
        func fail(_ p: XMLParser, _ e: CreatorFeedError) { if error == nil { error = e }; p.abortParsing() }
        func date(_ s: String) -> Date? {
            guard s.utf8.count <= 96 else { return nil }
            if let d = iso.date(from: s) ?? fractional.date(from: s) { return d }
            for formatter in rfc822 {
                if let d = formatter.date(from: s) { return d }
            }
            return nil
        }
        func address(_ raw: String?, at base: URL?) -> URL? {
            guard let raw, let u = CreatorFeedInput.url(raw, base: base),
                  CreatorFeedInput.addressKey(u) != CreatorFeedInput.addressKey(source) else { return nil }
            return u
        }
        func direct(_ node: Node) -> Bool {
            switch syntax { case .atom: return node.ns == atom; case .rdf: return node.ns == rss1; case .rss: return node.ns.isEmpty; case nil: return false }
        }
        func media(_ raw: String?, type: String?, at base: URL?) {
            guard entry?.media == nil, let u = address(raw, at: base), CreatorFeedInput.playable(u, mime: type) else { return }
            entry?.media = u
        }
        func parser(_ p: XMLParser, didStartElement tag: String, namespaceURI ns: String?, qualifiedName q: String?, attributes a: [String:String] = [:]) {
            nodes += 1
            if Task.isCancelled { p.abortParsing(); return }
            guard nodes <= 32_768, stack.count < 48, a.count <= 64 else { fail(p,.tooLarge); return }
            let parent = stack.last
            let inherited: URL? = stack.isEmpty ? source : parent?.base
            let base = a["xml:base"].map { CreatorFeedInput.url($0, base: inherited) } ?? inherited
            let n = Node(tag: tag, ns: ns ?? "", base: base); stack.append(n)
            let depth = stack.count
            if depth == 1 {
                if tag == "rss", n.ns.isEmpty { syntax = .rss }
                else if tag == "feed", n.ns == atom { syntax = .atom; validHeader = true }
                else if tag == "RDF", n.ns == rdf { syntax = .rdf }
                else { fail(p,.unsupportedFeed) }; return
            }
            if depth == 2, tag == "channel", direct(n), syntax != .atom { validHeader = true; return }
            if entry == nil {
                let isEntry = (syntax == .atom && depth == 2 && tag == "entry") ||
                    (syntax == .rss && depth == 3 && parent?.tag == "channel" && parent?.ns == "" && tag == "item") ||
                    (syntax == .rdf && depth == 2 && tag == "item")
                if isEntry, direct(n) {
                    entries += 1; guard entries <= CreatorFeedInput.maxEntries else { fail(p,.tooLarge); return }
                    entry = Entry(); entryDepth = depth
                    if syntax == .rdf { entry?.identifier = a["rdf:about"] ?? ""; entry?.guidURL = address(a["rdf:about"], at: base) }
                }; return
            }
            let child = depth == entryDepth+1
            if n.ns == mrss && tag == "content" && (child || (depth == entryDepth+2 && parent?.tag == "group" && parent?.ns == mrss)) {
                let hint = a["type"] ?? (["audio","video"].contains(a["medium"]) ? (a["medium"]! + "/unknown") : nil)
                media(a["url"], type: hint, at: base); return
            }
            guard child else { return }
            if n.ns == dc && tag == "date" { start("date",depth); return }
            guard direct(n) else { return }
            if syntax == .atom {
                switch tag {
                case "link":
                    let rel = (a["rel"] ?? "alternate").lowercased()
                    if rel == "enclosure" { media(a["href"], type:a["type"], at:base) }
                    else if rel == "alternate", let alternate = address(a["href"], at:base) {
                        let type = a["type"]?.lowercased().components(separatedBy:";").first
                        if [nil,"text/html","application/xhtml+xml"].contains(type), entry?.url == nil { entry?.url = alternate }
                        else if entry?.alternateFallback == nil { entry?.alternateFallback = alternate }
                        if let type, CreatorFeedInput.playable(alternate,mime:type), entry?.media == nil { entry?.media = alternate }
                    }
                case "content": media(a["src"], type:a["type"], at:base)
                case "title","id","published","updated": start(tag,depth)
                default: break
                }
            } else {
                switch tag {
                case "enclosure": media(a["url"], type:a["type"], at:base)
                case "title","link","pubDate","guid":
                    guidMayLink = a["isPermaLink"]?.lowercased() != "false"; start(tag,depth)
                default: break
                }
            }
        }
        func start(_ f: String, _ depth: Int) { capture = f; captureDepth = depth; text = ""; textBytes = 0 }
        func append(_ value: String) {
            guard !capture.isEmpty, textBytes < 8192 else { return }
            let available = 8192 - textBytes
            if value.utf8.count <= available { text += value; textBytes += value.utf8.count }
            else { text += String(decoding: value.utf8.prefix(available), as: UTF8.self); textBytes = 8192 }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { append(s) }
        func parser(_ p: XMLParser, foundCDATA d: Data) { if !capture.isEmpty { append(String(decoding: d.prefix(8192), as: UTF8.self)) } }
        func parser(_ p: XMLParser, didEndElement tag: String, namespaceURI ns: String?, qualifiedName q: String?) {
            let depth = stack.count
            guard let node = stack.popLast() else { fail(p,.invalidXML); return }
            if !capture.isEmpty, depth == captureDepth {
                let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
                switch capture {
                case "id": entry?.identifier = s; entry?.guidURL = address(s, at:nil)
                case "guid": entry?.identifier = s; if guidMayLink { entry?.guidURL = address(s, at:nil) }
                case "title":
                    entry?.title = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(256))
                case "link": if entry?.url == nil { entry?.url = address(s, at:node.base) }
                case "date","pubDate","published": if let d = date(s) { entry?.when = d }
                case "updated": if entry?.when == nil { entry?.when = date(s) }
                default: break
                }
                capture = ""; text = ""
            }
            if depth == entryDepth, let e = entry {
                entry = nil; entryDepth = 0
                let original = e.url ?? e.alternateFallback ?? e.guidURL
                let directMedia = e.media ?? original.flatMap { CreatorFeedInput.playable($0, mime: nil) ? $0 : nil }
                guard original != nil || directMedia != nil else { return }
                let key = e.identifier.isEmpty ? ("url:" + (original ?? directMedia!).absoluteString) : ("id:" + e.identifier)
                let id = CreatorFeedInput.hash(key)
                guard seen.insert(id).inserted else { return }
                items.append(.init(id:id, title:e.title.isEmpty ? FL("无标题") : e.title, date:e.when, original:original, media:directMedia))
            }
        }
        func parser(_ p: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { fail(p,.invalidXML) }
        func parser(_ p: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { fail(p,.invalidXML) }
    }
}
