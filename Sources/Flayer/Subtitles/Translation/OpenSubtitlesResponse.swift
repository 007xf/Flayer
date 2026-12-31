import Foundation

/// Presence only. Asking for this never reveals the user's saved key.
struct OpenSubtitlesKeyStatus: Equatable, Sendable {
    let source: MetadataKeyOrigin?
    let hasSavedKey: Bool
    var hasKey: Bool { source != nil }
}

struct OpenSubtitlesSearchResult: Sendable {
    let hits: [OnlineSubtitleHit]
    let signInExpired: Bool
}

struct OpenSubtitlesDownloadResult: Sendable {
    let data: Data
    var remaining: Int?
    var resetTime: Date?
}

struct OpenSubtitlesQuota: Sendable {
    let remaining: Int?
    let resetTime: Date?

    init(_ object: [String: Any]?, now: Date) {
        if let number = object?["remaining"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           let count = number as? Int, count >= 0 { remaining = count } else { remaining = nil }
        guard let raw = object?["reset_time_utc"] as? String, raw.utf8.count <= 64,
              raw.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})\z"#,
                        options: .regularExpression) != nil else { resetTime = nil; return }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractional = parser.date(from: raw)
        parser.formatOptions = [.withInternetDateTime]
        guard let date = fractional ?? parser.date(from: raw), date > now, date.timeIntervalSince(now) <= 48 * 3600
        else { resetTime = nil; return }
        resetTime = date
    }
}
