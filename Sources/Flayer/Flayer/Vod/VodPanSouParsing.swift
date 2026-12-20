import Foundation

enum VodPanSouParsing {
    static func page(_ wire: [String: Any], query: String, filter: VodPanSouFilter, limit: Int, session: UUID) throws -> VodPanSouPage {
        let body: [String: Any]
        if wire["code"] != nil {
            guard VodPanSouClient.nonnegativeInteger(wire["code"]) == 0, let data = wire["data"] as? [String: Any] else {
                throw VodPanSouError.invalidResponse
            }
            body = data
        } else { body = wire } // Upstream README also documents the unwrapped search payload.
        let total = VodPanSouClient.nonnegativeInteger(body["total"])
        guard let merged = body["merged_by_type"] as? [String: Any] else {
            // Go's omitempty: the normal zero-result response is {"total":0}.
            if total == 0 && body["merged_by_type"] == nil { return .init(results: [], truncated: false) }
            throw VodPanSouError.invalidResponse
        }
        guard let raw = merged["quark"] else { return .init(results: [], truncated: false) }
        guard let rows = raw as? [Any] else { throw VodPanSouError.invalidResponse }
        var seen: Set<URL> = [], items: [VodPanSouResult] = []
        var truncated = rows.count > 1000
        let dates = ISO8601DateFormatter()
        let subsecondDates = ISO8601DateFormatter()
        subsecondDates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for element in rows.prefix(1000) {
            guard let row = element as? [String: Any], let url = row["url"] as? String,
                  let share = VodPanSouShare(url, extractionCode: row["password"] as? String) else { continue }
            let note = text(row["note"], max: 2048) ?? ""
            guard filter.matches(note), seen.insert(share.url).inserted else { continue }
            if items.count == limit { truncated = true; break }
            let time: Date? = text(row["datetime"], max: 80).flatMap {
                guard !$0.hasPrefix("0001-") else { return nil }
                return dates.date(from: $0) ?? subsecondDates.date(from: $0)
            }
            items.append(.init(share: share, title: note.isEmpty ? query : note, source: text(row["source"], max: 256),
                               sourceDate: time, sizeBytes: VodPanSouClient.nonnegativeInteger(row["size_bytes"]),
                               sizeText: sizeText(row, note: note), session: session))
        }
        return .init(results: items, truncated: truncated)
    }

    static func checks(_ json: [String: Any], requested: [URL]) throws -> [VodPanSouCheck] {
        guard let rows = json["results"] as? [Any], rows.count <= 256 else { throw VodPanSouError.invalidResponse }
        let allowed = Set(requested.map(\.absoluteString))
        var answers: [String: VodPanSouCheck] = [:], ambiguous: Set<String> = []
        for value in rows {
            // Match the original input URL (not a provider-supplied normalized_url/redirect).
            guard let row = value as? [String: Any], row["disk_type"] as? String == "quark",
                  let original = row["url"] as? String, allowed.contains(original), let url = URL(string: original) else { continue }
            if answers[original] != nil { ambiguous.insert(original); continue }
            answers[original] = .init(url: url, state: (row["state"] as? String).flatMap(VodPanSouValidity.init(rawValue:)) ?? .uncertain,
                                      checkedAt: millis(row["checked_at"]), expiresAt: millis(row["expires_at"]))
        }
        return requested.map { url in
            if !ambiguous.contains(url.absoluteString), let answer = answers[url.absoluteString] { return answer }
            return .init(url: url, state: .uncertain, checkedAt: nil, expiresAt: nil)
        }
    }
    private static func sizeText(_ row: [String: Any], note: String) -> String? {
        // Standard PanSou has no byte-size field. Preserve an explicit label if present, never guess from a title number.
        if let size = text(row["size"], max: 64),
           size.range(of: #"(?i)^\d{1,9}(?:\.\d{1,4})?\s*(?:[KMGT]i?B|B)$"#, options: .regularExpression) != nil { return size }
        guard let expression = sizeLabelExpression, let match = expression.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)),
              let range = Range(match.range(at: 1), in: note) else { return nil }
        return String(note[range])
    }
    private static let sizeLabelExpression = try? NSRegularExpression(pattern: #"(?i)(?:大小|size)\s*[:：]\s*(\d{1,9}(?:\.\d{1,4})?\s*(?:[KMGT]i?B|B))\b"#)  // l10n-ignore: Pattern matches a byte-size label in incoming metadata.

    private static func millis(_ value: Any?) -> Date? {
        guard let n = VodPanSouClient.nonnegativeInteger(value), n > 0, n < 253_402_300_800_000 else { return nil }
        return Date(timeIntervalSince1970: Double(n)/1000)
    }
    private static func text(_ value: Any?, max: Int) -> String? {
        guard let raw = value as? String, raw.utf8.count <= max else { return nil }
        let cleaned = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
