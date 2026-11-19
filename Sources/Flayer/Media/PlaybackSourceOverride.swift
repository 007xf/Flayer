import Foundation

/// Per-URL launch details that `FlayerOpenRequest` cannot carry: an explicit /title= and the
/// /user_agent=, /referer= and /headers= network switches. The coordinator keeps them in memory
/// only. They are never persisted, logged, written to evidence or shown in OSD text.
public struct PlaybackSourceOverride: Equatable, Sendable {
    public private(set) var title: String?
    public private(set) var userAgent: String?
    public private(set) var referer: String?
    public private(set) var headers: [String: String] = [:]
    /// Entries removed while sanitizing: empty or invalid values, invalid names and
    /// case-insensitive duplicates. Only this count may be shown to the user.
    public private(set) var droppedHeaderCount = 0

    /// Sanitizes what MPVBackend.load would otherwise reject as a whole: header names must be
    /// RFC 7230 tokens, values must not contain control characters, names are unique ignoring
    /// case, and an explicit user agent or referer replaces the same header in `headers`.
    public init(title: String? = nil, userAgent: String? = nil, referer: String? = nil, headers: [String: String] = [:]) {
        var dropped = 0
        func value(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, Self.isValidValue(text) else { dropped += 1; return nil }
            return text
        }
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = trimmedTitle?.isEmpty == false ? trimmedTitle : nil
        self.userAgent = value(userAgent)
        self.referer = value(referer)
        var kept: [String: (name: String, value: String)] = [:]
        // Sorted so the outcome of a case-insensitive collision does not depend on dictionary order.
        for name in headers.keys.sorted() {
            let key = name.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.unicodeScalars.allSatisfy(Self.tokenCharacters.contains) else { dropped += 1; continue }
            guard let text = value(headers[name]) else { continue }
            if kept[key.lowercased()] != nil { dropped += 1 }
            kept[key.lowercased()] = (key, text)
        }
        if self.userAgent != nil { kept.removeValue(forKey: "user-agent") }
        if self.referer != nil { kept.removeValue(forKey: "referer") }
        self.headers = Dictionary(uniqueKeysWithValues: kept.values.map { ($0.name, $0.value) })
        droppedHeaderCount = dropped
    }

    public var carriesNetwork: Bool { userAgent != nil || referer != nil || !headers.isEmpty }
    public var isEmpty: Bool { title == nil && !carriesNetwork }

    /// `source` with this title and, for network sources only, these request details merged over
    /// its own (a playlist's #EXTVLCOPT values). The result is sanitized as a whole.
    public func applied(to source: MediaSource) -> MediaSource {
        var output = source
        if let title { output.title = title }
        guard carriesNetwork, !source.url.isFileURL else { return output }
        var merged = source.headers
        for (name, value) in headers {
            merged = merged.filter { $0.key.lowercased() != name.lowercased() }
            merged[name] = value
        }
        let combined = PlaybackSourceOverride(userAgent: userAgent ?? source.userAgent, referer: referer ?? source.referer, headers: merged)
        output.userAgent = combined.userAgent
        output.referer = combined.referer
        output.headers = combined.headers
        return output
    }

    private static let tokenCharacters = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    /// The rule MPVBackend.load applies: no control characters, tab included.
    private static func isValidValue(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }
}
