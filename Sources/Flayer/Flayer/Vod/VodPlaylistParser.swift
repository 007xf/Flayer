import Foundation

/// One directly playable episode entry parsed from MacCMS `vod_play_url`.
public struct VodEpisode: Equatable, Hashable, Sendable {
    /// 1-based sequential episode index within its line.
    public var number: Int
    /// Episode label reported by the source (or synthesized "第N集" when omitted).
    public var label: String
    /// False for a localized UI placeholder generated from its list position, not an episode number supplied by the source.
    public var hasSourceLabel: Bool
    /// Transient playable stream URL (http/https). Never written to disk or logs.
    public var streamURL: URL

    public init(number: Int, label: String, streamURL: URL, hasSourceLabel: Bool = true) {
        self.number = number
        self.label = label
        self.hasSourceLabel = hasSourceLabel
        self.streamURL = streamURL
    }
}

/// One play line (source group) parsed from index-aligned `vod_play_from` and `vod_play_url`.
public struct VodPlayLine: Equatable, Hashable, Sendable, Identifiable {
    /// 0-based index in the source's aligned `vod_play_from` / `vod_play_url` lists.
    public var index: Int
    /// Stable label; the parser disambiguates omitted or repeated names by their original slot.
    public var name: String
    /// Directly playable episodes in source order.
    public var episodes: [VodEpisode]

    public var id: String { "\(index):\(name)" }

    public init(index: Int, name: String, episodes: [VodEpisode]) {
        self.index = index
        self.name = name
        self.episodes = episodes
    }
}

/// Pure parser and serializer for MacCMS v10 `vod_play_from` / `vod_play_url` and `vod_content`.
/// Separator constants are kept in one place so a dialect change is a one-line fix.
public enum VodPlaylistParser {
    public static let lineSeparator = "$$$"
    public static let episodeSeparator = "#"
    public static let fieldSeparator = "$"

    public static let directPlayExtensions: Set<String> = ["m3u8", "m3u", "mp4", "mkv", "flv", "ts", "mov", "webm", "m4v"]
    private static let webPageExtensions: Set<String> = ["html", "htm", "shtml", "xhtml", "php", "asp", "aspx", "jsp"]

    /// Parses index-aligned `vod_play_from` and `vod_play_url` into playable lines.
    ///
    /// Rules:
    /// - `$$$` splits lines; trailing empty URL groups are dropped; count mismatch keeps the shorter side.
    /// - `#` and line breaks (`\r\n`, `\n`, `\r`) split episodes; empty chunks are dropped.
    /// - `$` splits `name$url` (and optional trailing 3-part `$flag` without breaking `$` inside URLs).
    /// - Bare URLs and empty names receive sequential labels (`第1集`, `第2集`, …).
    /// - Only directly playable http(s) stream URLs are kept; web-player pages and non-http(s) schemes are dropped.
    /// - Lines with no remaining playable episodes are dropped.
    public static func parse(playFrom: String?, playURL: String?) -> [VodPlayLine] {
        guard let rawURL = playURL?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
            return []
        }
        let urlGroups = splitLines(rawURL)
        guard !urlGroups.isEmpty else { return [] }

        // An explicit blank name (even the final one) can still have a playable URL group.
        let names = (playFrom ?? "").components(separatedBy: lineSeparator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let fromGroups = names.allSatisfy(\.isEmpty) ? Array(repeating: "", count: urlGroups.count) : names
        let count = min(fromGroups.count, urlGroups.count)
        guard count > 0 else { return [] }

        var lines: [VodPlayLine] = []
        lines.reserveCapacity(count)

        // Records carry the name, not the index. Reserve unique source names first so a
        // real "#1" cannot be shadowed. Never translate a key used for later replay.
        var reserved = Set<String>(), repeated = Set<String>()
        for name in fromGroups.prefix(count) where !reserved.insert(name).inserted {
            repeated.insert(name)
        }
        for idx in 0..<count {
            let name = fromGroups[idx]
            let episodes = parseEpisodes(urlGroups[idx], lineName: name)
            guard !episodes.isEmpty else { continue }
            var lineName = name
            if name.isEmpty || repeated.contains(name) {
                let base = (name.isEmpty ? "" : name + " ") + "#\(idx + 1)"
                lineName = base
                var suffix = 2
                while !reserved.insert(lineName).inserted {
                    lineName = "\(base).\(suffix)"
                    suffix += 1
                }
            }
            lines.append(VodPlayLine(index: idx, name: lineName, episodes: episodes))
        }
        return lines
    }

    /// Serializes parsed lines back into `(vod_play_from, vod_play_url)` form.
    public static func serialize(_ lines: [VodPlayLine]) -> (playFrom: String, playURL: String) {
        let playFrom = lines.map(\.name).joined(separator: lineSeparator)
        let playURL = lines.map { line in
            line.episodes.map { episode in
                episode.hasSourceLabel ? "\(episode.label)\(fieldSeparator)\(episode.streamURL.absoluteString)" : episode.streamURL.absoluteString
            }.joined(separator: episodeSeparator)
        }.joined(separator: lineSeparator)
        return (playFrom, playURL)
    }

    /// Whether `url` is a well-formed http(s) URL that looks directly playable by libmpv rather than a web player page.
    public static func isDirectlyPlayable(_ url: URL, lineName: String = "") -> Bool {
        guard url.absoluteString.utf8.count <= 16_384,
              let decoded = url.absoluteString.removingPercentEncoding, !decoded.contains("\\"),
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            return false
        }
        let ext = url.pathExtension.lowercased()
        if webPageExtensions.contains(ext) {
            return false
        }
        if directPlayExtensions.contains(ext) {
            return true
        }
        // Hints are meaningful only for extensionless routes, never disguised image/web URLs.
        guard ext.isEmpty else { return false }
        let markers: Set<String> = ["hls", "m3u8"]
        if lineName.utf8.count <= 128,
           lineName.lowercased().components(separatedBy: .alphanumerics.inverted).contains(where: markers.contains) {
            return true
        }
        let segments = parts.percentEncodedPath.split(separator: "/")
        if segments.count <= 32, segments.contains(where: { markers.contains($0.lowercased()) }) { return true }
        guard (parts.percentEncodedQuery?.utf8.count ?? 0) <= 2048 else { return false }
        let items = parts.queryItems ?? []
        return items.count <= 16 && items.contains { item in
            ["type", "format"].contains(item.name.lowercased()) && markers.contains(item.value?.lowercased() ?? "")
        }
    }

    /// Strips HTML tags and decodes common HTML entities in `vod_content` to plain text.
    public static func stripHTML(_ raw: String?) -> String {
        guard var text = raw, !text.isEmpty else { return "" }
        // Convert block/line-break tags into newlines before stripping remaining tags.
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</(?:p|div|li|h[1-6])>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?s)<[^>]+>"#, with: "", options: .regularExpression)
        text = decodeHTMLEntities(text)
        text = text.replacingOccurrences(of: "\u{00A0}", with: " ")
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let cleanedLines = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
        return cleanedLines.joined(separator: "\n")
    }

    // MARK: Internals

    private static func splitLines(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        var parts = raw.components(separatedBy: lineSeparator)
        while let last = parts.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.removeLast()
        }
        return parts
    }

    private static func parseEpisodes(_ rawGroup: String, lineName: String) -> [VodEpisode] {
        let normalized = rawGroup
            .replacingOccurrences(of: "\r\n", with: episodeSeparator)
            .replacingOccurrences(of: "\n", with: episodeSeparator)
            .replacingOccurrences(of: "\r", with: episodeSeparator)
        let chunks = normalized.components(separatedBy: episodeSeparator)

        var episodes: [VodEpisode] = []
        episodes.reserveCapacity(chunks.count)

        for rawChunk in chunks {
            let chunk = rawChunk.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !chunk.isEmpty else { continue }
            guard let (rawLabel, rawAddress) = splitEpisodeChunk(chunk, lineName: lineName),
                  let url = parseValidatedStreamURL(rawAddress),
                  isDirectlyPlayable(url, lineName: lineName) else {
                continue
            }
            let number = episodes.count + 1
            let label = rawLabel.isEmpty ? FL("第 \(number) 集") : rawLabel
            episodes.append(VodEpisode(number: number, label: label, streamURL: url, hasSourceLabel: !rawLabel.isEmpty))
        }
        return episodes
    }

    private static func parseValidatedStreamURL(_ rawAddress: String) -> URL? {
        guard !rawAddress.isEmpty,
              !rawAddress.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              }),
              let parts = URLComponents(string: rawAddress),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            return nil
        }
        return parts.url
    }

    private static func splitEpisodeChunk(_ chunk: String, lineName: String) -> (label: String, url: String)? {
        // Bare URL (possibly containing `$` in path/query, trailing `$`, or `$flag`): starts directly with http(s)://.
        if looksLikeHTTPURL(chunk) {
            let cleaned = stripTrailingFlagIfPresent(from: chunk, lineName: lineName)
            return ("", cleaned)
        }

        guard let firstDollar = chunk.range(of: fieldSeparator) else {
            // No `$` and not an http(s) URL (e.g. non-http scheme or garbage).
            return nil
        }

        let namePart = String(chunk[..<firstDollar.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let restPart = String(chunk[firstDollar.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !restPart.isEmpty, looksLikeHTTPURL(restPart) else {
            return nil
        }

        let cleanedURL = stripTrailingFlagIfPresent(from: restPart, lineName: lineName)
        return (namePart, cleanedURL)
    }

    /// Strips a trailing `$flag` in 3-part `name$url$flag` entries while preserving `$` inside URL paths/queries.
    private static func stripTrailingFlagIfPresent(from candidate: String, lineName: String) -> String {
        guard let lastDollar = candidate.range(of: fieldSeparator, options: .backwards) else {
            return candidate
        }
        let before = String(candidate[..<lastDollar.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = String(candidate[lastDollar.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksLikeHTTPURL(before), URL(string: before) != nil else {
            return candidate
        }
        if suffix.isEmpty {
            return before
        }
        if isLikelyFlagToken(suffix, lineName: lineName, urlPart: before) {
            return before
        }
        return candidate
    }

    private static func isLikelyFlagToken(_ suffix: String, lineName: String, urlPart: String) -> Bool {
        if !lineName.isEmpty, suffix.caseInsensitiveCompare(lineName) == .orderedSame {
            return true
        }
        // Never treat a `$suffix` inside a query string as an unknown 3rd-part flag unless it matches `lineName`.
        guard !urlPart.contains("?"), !urlPart.contains("#") else {
            return false
        }
        guard (1...32).contains(suffix.count),
              suffix.unicodeScalars.allSatisfy({
                  ($0.value >= 0x30 && $0.value <= 0x39)
                      || ($0.value >= 0x41 && $0.value <= 0x5A)
                      || ($0.value >= 0x61 && $0.value <= 0x7A)
                      || $0 == "_" || $0 == "-"
              }) else {
            return false
        }
        guard let parsed = URL(string: urlPart) else { return false }
        let ext = parsed.pathExtension.lowercased()
        return directPlayExtensions.contains(ext) || suffix.lowercased().contains("m3u8")
    }

    private static func looksLikeHTTPURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex
        while index < input.endIndex {
            if input[index] == "&",
               let semi = input[index...].firstIndex(of: ";"),
               input.distance(from: index, to: semi) <= 12 {
                let entity = String(input[input.index(after: index)..<semi])
                if let decoded = decodeSingleEntity(entity) {
                    output.append(decoded)
                    index = input.index(after: semi)
                    continue
                }
            }
            output.append(input[index])
            index = input.index(after: index)
        }
        return output
    }

    private static func decodeSingleEntity(_ entity: String) -> String? {
        switch entity.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "ldquo": return "\u{201C}"
        case "rdquo": return "\u{201D}"
        case "lsquo": return "\u{2018}"
        case "rsquo": return "\u{2019}"
        case "mdash": return "\u{2014}"
        case "ndash": return "\u{2013}"
        case "hellip": return "\u{2026}"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                if let value = UInt32(entity.dropFirst(2), radix: 16), let scalar = UnicodeScalar(value) {
                    return String(scalar)
                }
            } else if entity.hasPrefix("#") {
                if let value = UInt32(entity.dropFirst(1), radix: 10), let scalar = UnicodeScalar(value) {
                    return String(scalar)
                }
            }
            return nil
        }
    }
}
