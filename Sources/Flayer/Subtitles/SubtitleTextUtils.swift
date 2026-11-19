import Foundation

// MARK: - Time parsing / formatting

/// Timecode helpers for SRT (hh:mm:ss,mmm), ASS (h:mm:ss.cc) and WebVTT
/// (mm:ss.mmm or hh:mm:ss.mmm) subtitle files.
public enum SubtitleTime {
    /// Generic clock parser: accepts hh:mm:ss.ms, hh:mm:ss,ms, mm:ss and seconds.
    public static func parseClock(_ raw: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        let negative = text.hasPrefix("-")
        if negative { text.removeFirst() }
        text = text.replacingOccurrences(of: ",", with: ".")
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var seconds = 0.0
        for part in parts {
            guard !part.isEmpty, let value = Double(part) else { return nil }
            seconds = seconds * 60 + value
        }
        return negative ? -seconds : seconds
    }

    /// SRT/VTT timestamp: strips trailing position data (X1:.. Y1:..).
    public static func parseTimestamp(_ raw: String) -> Double? {
        let token = raw.trimmingCharacters(in: .whitespaces)
            .split(separator: " ", omittingEmptySubsequences: true)
            .first.map(String.init) ?? ""
        return parseClock(token)
    }

    public static func formatSRT(_ time: Double) -> String {
        let clamped = max(0, time)
        let totalMilliseconds = Int((clamped * 1000).rounded())
        let hours = totalMilliseconds / 3_600_000
        let minutes = (totalMilliseconds % 3_600_000) / 60_000
        let seconds = (totalMilliseconds % 60_000) / 1000
        let millis = totalMilliseconds % 1000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, seconds, millis)
    }

    public static func formatASS(_ time: Double) -> String {
        let clamped = max(0, time)
        let totalCentiseconds = Int((clamped * 100).rounded())
        let hours = totalCentiseconds / 360_000
        let minutes = (totalCentiseconds % 360_000) / 6000
        let seconds = (totalCentiseconds % 6000) / 100
        let centis = totalCentiseconds % 100
        return String(format: "%d:%02d:%02d.%02d", hours, minutes, seconds, centis)
    }

    public static func formatVTT(_ time: Double) -> String {
        let clamped = max(0, time)
        let totalMilliseconds = Int((clamped * 1000).rounded())
        let hours = totalMilliseconds / 3_600_000
        let minutes = (totalMilliseconds % 3_600_000) / 60_000
        let seconds = (totalMilliseconds % 60_000) / 1000
        let millis = totalMilliseconds % 1000
        if hours > 0 {
            return String(format: "%02d:%02d:%02d.%03d", hours, minutes, seconds, millis)
        }
        return String(format: "%02d:%02d.%03d", minutes, seconds, millis)
    }
}

// MARK: - ASS override tag processing

/// Result of stripping ASS override blocks from a Dialogue line.
public struct ASSDisplayText: Sendable {
    public var text: String = ""
    public var alignment: Int = 0
    public var position: SubtitlePosition?
    public var isKaraoke: Bool = false
    public var isDrawing: Bool = false
    public var hasFade: Bool = false
}

/// Strips markup from subtitle text and extracts positioning hints. All formats
/// funnel through here so SubtitleCue.text is always renderable plain text.
public enum SubtitleTextSanitizer {
    // MARK: ASS

    /// Removes ASS/SSA override blocks ({...}) and converts \N, \n, \h escapes.
    public static func stripASSTags(_ raw: String, baseAlignment: Int = 0) -> ASSDisplayText {
        var result = ASSDisplayText()
        result.alignment = baseAlignment
        var output = ""
        var index = raw.startIndex
        while index < raw.endIndex {
            let character = raw[index]
            if character == "{" {
                if let close = raw[index...].firstIndex(of: "}") {
                    let body = String(raw[raw.index(after: index)..<close])
                    parseOverrideBlock(body, into: &result)
                    index = raw.index(after: close)
                    continue
                }
            }
            output.append(character)
            index = raw.index(after: index)
        }
        output = output
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        result.text = output
        return result
    }

    private static func parseOverrideBlock(_ body: String, into result: inout ASSDisplayText) {
        var index = body.startIndex
        while index < body.endIndex {
            guard body[index] == "\\" else {
                index = body.index(after: index)
                continue
            }
            var cursor = body.index(after: index)
            var name = ""
            while cursor < body.endIndex, body[cursor].isLetter {
                name.append(body[cursor])
                cursor = body.index(after: cursor)
            }
            // Parameters run until the next backslash.
            let parameterStart = cursor
            while cursor < body.endIndex, body[cursor] != "\\" {
                cursor = body.index(after: cursor)
            }
            let rawParameter = String(body[parameterStart..<cursor]).trimmingCharacters(in: .whitespaces)
            // \pos(192,250) / \move(0,0,100,100) wrap their arguments in parentheses.
            let parameter = rawParameter.trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            switch name.lowercased() {
            case "an":
                if let value = Int(parameter), (1...9).contains(value) { result.alignment = value }
            case "a":
                if let value = Int(parameter), let mapped = legacyAlignment(value) { result.alignment = mapped }
            case "pos":
                let parts = parameter.split(separator: ",")
                if parts.count >= 2, let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                   let y = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                    result.position = SubtitlePosition(x: x, y: y)
                }
            case "move":
                let parts = parameter.split(separator: ",")
                if parts.count >= 2, let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                   let y = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                    result.position = SubtitlePosition(x: x, y: y)
                }
            case "k", "kf", "ko", "kt":
                result.isKaraoke = true
            case "p":
                if let value = Int(parameter), value > 0 { result.isDrawing = true }
                if let value = Int(parameter), value == 0 { result.isDrawing = false }
            case "fad", "fade":
                result.hasFade = true
            default:
                break
            }
            index = cursor
        }
    }

    private static func legacyAlignment(_ value: Int) -> Int? {
        switch value {
        case 1: return 1
        case 2: return 2
        case 3: return 3
        case 5: return 7
        case 6: return 8
        case 7: return 9
        case 9: return 4
        case 10: return 5
        case 11: return 6
        default: return nil
        }
    }

    // MARK: HTML / WebVTT / SRT

    private static let htmlTagPattern = try! NSRegularExpression(pattern: "<[^>]*>", options: [])

    /// Removes HTML-style tags (SRT/SAMI/WebVTT), preserving <br> as newlines.
    public static func stripHTMLTags(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</p\\s*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</div\\s*>", with: "\n", options: .regularExpression)
        text = htmlTagPattern.stringByReplacingMatches(in: text,
                                                       range: NSRange(text.startIndex..<text.endIndex, in: text),
                                                       withTemplate: "")
        text = ClassicText.decodeHTMLEntities(text)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts an explicit alignment override such as {\an8} from SRT lines.
    public static func extractIntentionalAlignment(_ text: String) -> (alignment: Int, cleaned: String) {
        guard let regex = try? NSRegularExpression(pattern: "\\{\\\\an([1-9])\\}") else { return (0, text) }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        guard let last = matches.last, let capture = Range(last.range(at: 1), in: text) else { return (0, text) }
        let alignment = Int(text[capture]) ?? 0
        let cleaned = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return (alignment, cleaned)
    }

    // MARK: MicroDVD / MPL2 / TMP

    /// Removes MicroDVD control codes ({Y:i}, {F:Arial}, {C:$BBGGRR}, {P:...}).
    public static func stripMicroDVDCodes(_ raw: String) -> String {
        let text = raw.replacingOccurrences(of: "\\{[YFCP]:[^}]*\\}", with: "", options: .regularExpression)
        return text.replacingOccurrences(of: "|", with: "\n")
    }

    // MARK: General

    public static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Very small diff of tags that indicate italics (kept for future styled runs).
    public static func containsItalic(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("<i>") || lower.contains("{\\i1}") || lower.contains("{\\i1}")
    }
}
