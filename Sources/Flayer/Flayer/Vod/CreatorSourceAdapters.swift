import Foundation

enum CreatorPublicationRoute: String, Codable, Sendable { case directFeed, advertisedFeed, publicPageIndex }
struct CreatorSourcePolicy: Codable, Equatable, Sendable {
    var enabled = true
    var publicHomepage: URL?
    var usePageIndex = false
    var revision = UUID()
}
struct CreatorSourceHealth: Codable, Equatable, Sendable {
    var lastRoute: CreatorPublicationRoute?, lastError: CreatorFeedError?, lastSuccess: Date?
    var missingSince: Date?, nextRecovery: Date?, rateLimitedUntil: Date?
}
struct CreatorRecoveryPreview: Sendable {
    let id:UUID, address:URL, itemCount:Int, discovered:Date
}
struct CreatorStagedReplacement: Codable, Sendable {
    let id:UUID, address:URL, items:[CreatorFeedItem], discovered:Date
}
struct CreatorSourceStatus: Sendable {
    let enabled: Bool, recoveryEnabled: Bool, pageIndexEnabled: Bool, cachedItems: Int
    let lastRoute: CreatorPublicationRoute?, lastError: CreatorFeedError?, lastSuccess: Date?
    let nextRecovery: Date?, rateLimitedUntil: Date?
}
struct CreatorSourceFault: Error, Sendable {
    let reason: CreatorFeedError, missing: Bool, retry: Date?
    init(_ reason: CreatorFeedError, missing: Bool = false, retry: Date? = nil) {
        self.reason = reason; self.missing = missing; self.retry = retry
    }
}
enum CreatorSourceAdapters {
    static let accept = "application/feed+json, application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, application/json;q=0.8, */*;q=0.1"
    static func parse(_ data: Data, at url: URL) throws -> [CreatorFeedItem] {
        guard !data.isEmpty else { throw CreatorFeedError.invalidXML }
        guard data.count <= CreatorFeedInput.maxBody else { throw CreatorFeedError.tooLarge }
        let raw = data.starts(with:[0xef,0xbb,0xbf]) ? data.dropFirst(3) : data[...]
        if raw.first(where:{ ![9,10,13,32].contains($0) }) == 123 { return try jsonFeed(data,at:url) }
        return try CreatorFeedXML.parse(data,source:url)
    }
    static func safeTitle(_ value: String?, fallback: String = FL("无标题")) -> String {
        let s = (value ?? "").prefix(1024).split(whereSeparator:\.isWhitespace).joined(separator:" ")
        let clipped = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(256))
        return clipped.isEmpty ? fallback : clipped
    }
    /// Create one pair per document, never a shared cross-thread formatter or one formatter per entry.
    struct Dates {
        let plain=ISO8601DateFormatter(), fraction=ISO8601DateFormatter()
        init() { fraction.formatOptions=[.withInternetDateTime,.withFractionalSeconds] }
        func parse(_ value:String?)->Date? {
            guard let value, value.utf8.count<=64 else { return nil }
            return plain.date(from:value) ?? fraction.date(from:value)
        }
    }
    // Bound depth before JSONSerialization allocates a DOM; punctuation inside quoted strings does not count.
    static func object(_ data: Data, cap: Int, depth: Int = 40) throws -> Any {
        guard data.count <= cap else { throw CreatorFeedError.tooLarge }
        var level = 0, quoted = false, escaped = false, nodes = 0, separators = 0
        for c in data {
            if quoted {
                if escaped { escaped = false } else if c == 92 { escaped = true } else if c == 34 { quoted = false }
            } else if c == 34 { quoted = true }
            else if c == 123 || c == 91 { level += 1; nodes += 1; guard level <= depth, nodes <= 16_384 else { throw CreatorFeedError.tooLarge } }
            else if c == 44 || c == 58 { separators += 1; guard separators <= 32_768 else { throw CreatorFeedError.tooLarge } }
            else if c == 125 || c == 93 { level -= 1; guard level >= 0 else { throw CreatorFeedError.unsupportedFeed } }
        }
        guard level == 0, !quoted, let v = try? JSONSerialization.jsonObject(with:data) else { throw CreatorFeedError.unsupportedFeed }
        return v
    }
    static func jsonFeed(_ data: Data, at source: URL) throws -> [CreatorFeedItem] {
        let doc = try object(data,cap:CreatorFeedInput.maxBody)
        guard let root = doc as? [String:Any],
              let version = root["version"] as? String, ["https://jsonfeed.org/version/1.1","https://jsonfeed.org/version/1"].contains(version),
              let title = root["title"] as? String, !title.isEmpty, let rows = root["items"] as? [[String:Any]]
        else { throw CreatorFeedError.unsupportedFeed }
        guard rows.count <= CreatorFeedInput.maxEntries else { throw CreatorFeedError.tooLarge }
        let dates=Dates();var seen = Set<String>(), items: [CreatorFeedItem] = []
        for row in rows {
            try Task.checkCancellation()
            guard let identifier = row["id"] as? String, !identifier.isEmpty, identifier.utf8.count <= 8192,
                  row["content_text"] is String || row["content_html"] is String else { continue }
            func address(_ any: Any?) -> URL? {
                guard let s = any as? String, let url = CreatorFeedInput.url(s), CreatorFeedInput.addressKey(url) != CreatorFeedInput.addressKey(source) else { return nil }
                return url
            }
            let original = address(row["url"]) ?? address(row["external_url"])
            let attachments = row["attachments"] as? [[String:Any]] ?? []
            guard attachments.count <= 64 else { throw CreatorFeedError.tooLarge }
            let media = attachments.lazy.compactMap { a -> URL? in
                guard let u = address(a["url"]), let mime = a["mime_type"] as? String,
                      CreatorFeedInput.playable(u,mime:mime) else { return nil }; return u
            }.first ?? original.flatMap { CreatorFeedInput.playable($0,mime:nil) ? $0 : nil }
            let id = CreatorFeedInput.hash("id:"+identifier)
            guard original != nil || media != nil, seen.insert(id).inserted else { continue }
            // Never parse content_html or store the article body. Entries lacking titles get a neutral label.
            items.append(.init(id:id,title:safeTitle(row["title"] as? String),date:dates.parse(row["date_published"] as? String) ?? dates.parse(row["date_modified"] as? String),original:original,media:media))
        }
        return items
    }
    static func retryAfter(_ raw: String?, now: Date) -> Date {
        guard let value = CreatorFeedInput.validator(raw) else { return now.addingTimeInterval(900) }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), !value.isEmpty {
            if let n = Double(value), n.isFinite { return now.addingTimeInterval(max(60,min(n,253_402_300_799-now.timeIntervalSince1970))) }
            return .distantFuture
        }
        let f = DateFormatter(); f.locale = Locale(identifier:"en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT:0)
        f.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let d = f.date(from:value) { return max(d,now.addingTimeInterval(60)) }
        return now.addingTimeInterval(900)
    }
}
