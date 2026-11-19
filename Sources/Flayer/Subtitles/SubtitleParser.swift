import Foundation

/// Dispatches subtitle data to the right parser and detects the format from the
/// file extension or the content (mirroring the classic subtitle loader).
public enum SubtitleParser {
    // MARK: Public

    public static func parse(url: URL, encodingPreference: String = "auto") throws -> SubtitleDocument {
        let data = try Data(contentsOf: url)
        return parse(data: data, url: url, encodingPreference: encodingPreference)
    }

    public static func parse(data: Data, url: URL? = nil, encodingPreference: String = "auto") -> SubtitleDocument {
        // Binary VobSub (.sub/.idx) is an image format: classic renders it with
        // a built-in DVD subtitle decoder, which has no native macOS equivalent in
        // this port. Report it explicitly instead of decoding garbage.
        if isVobSub(data) {
            return SubtitleDocument(format: .unknown,
                                    warnings: ["VobSub/IDX image subtitles are not supported natively. Convert to SRT/ASS or enable OCR-based subtitles."],
                                    encodingName: "binary")
        }
        let decoded = SubtitleTextDecoder.decode(data: data, preference: encodingPreference)
        let format = detectFormat(url: url, text: decoded.text)
        var document = parse(text: decoded.text, format: format)
        document.encodingName = decoded.encodingName
        return document
    }

    public static func parse(text: String, format: SubtitleFormat) -> SubtitleDocument {
        let normalized = SubtitleTextSanitizer.normalizeNewlines(text)
        switch format {
        case .srt:
            return SRTParser.parse(normalized)
        case .ass, .ssa:
            return ASSubtitleParser.parse(normalized, format: format)
        case .webVTT:
            return WebVTTParser.parse(normalized)
        case .sami:
            return SAMIParser.parse(normalized)
        case .microDVD:
            return MicroDVDParser.parse(normalized)
        case .mpl2:
            return MPL2Parser.parse(normalized)
        case .tmp:
            return TMPParser.parse(normalized)
        case .subViewer:
            return SubViewerParser.parse(normalized)
        case .youTubeXML:
            return YouTubeXMLParser.parse(normalized)
        case .unknown:
            return SubtitleDocument(format: .unknown, warnings: ["Unknown subtitle format"])
        }
    }

    /// Format detection: extension first, then content sniffing.
    public static func detectFormat(url: URL?, text: String) -> SubtitleFormat {
        if let url, let format = SubtitleFormat(fileExtension: url.pathExtension), format != .unknown {
            // .sub is usually MicroDVD but may be SubViewer; .xml is YouTube timed text.
            if url.pathExtension.lowercased() == "sub", SubViewerParser.looksLikeSubViewer(text) {
                return .subViewer
            }
            return format
        }
        return detectFormat(text: text)
    }

    public static func detectFormat(text: String) -> SubtitleFormat {
        let trimmed = String(text.drop(while: { $0 == "\u{FEFF}" || $0.isWhitespace }))
        let head = String(trimmed.prefix(8192)).lowercased()
        if head.hasPrefix("webvtt") { return .webVTT }
        if head.contains("[script info]") || head.contains("[events]") {
            return head.contains("[v4+ styles]") ? .ass : .ssa
        }
        if head.contains("<sami") || head.contains("<sync") { return .sami }
        if head.contains("<transcript") || head.contains("<text start=") { return .youTubeXML }
        if head.contains("-->") { return .srt }
        if head.contains("[information]") || SubViewerParser.looksLikeSubViewer(text) { return .subViewer }
        if text.range(of: "^\\{\\d+\\}\\{\\d+\\}", options: [.regularExpression, .anchored]) != nil { return .microDVD }
        if text.range(of: "^\\[\\d+\\]\\[\\d+\\]", options: [.regularExpression, .anchored]) != nil { return .mpl2 }
        if text.range(of: "(?m)^\\d{1,2}:\\d{1,2}:\\d{1,2}[:,]", options: .regularExpression) != nil { return .tmp }
        if text.range(of: "^\\d+\\s*$", options: [.regularExpression, .anchored]) != nil { return .srt }
        return .srt
    }

    static func isVobSub(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(4))
        return bytes == [0x00, 0x00, 0x01, 0xBA]
    }
}

// MARK: - SRT

/// SubRip parser. Tolerates missing indices, CRLF, coordinates after the
/// timestamps and (classic extension) ASS-style alignment overrides {\anN}.
enum SRTParser {
    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .srt)
        var cues: [SubtitleCue] = []
        let lines = text.components(separatedBy: "\n")
        var index = 0
        var cueNumber = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                index += 1
                continue
            }
            if !line.contains("-->") {
                let next = nextNonEmpty(lines, from: index + 1)
                if next < lines.count && lines[next].contains("-->") {
                    index = next
                    continue
                }
                index += 1
                continue
            }
            let times = splitTimestampLine(line)
            guard let times else {
                document.warnings.append("SRT: malformed timestamp at line \(index + 1)")
                index += 1
                continue
            }
            index += 1
            var textLines: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { index += 1; break }
                if trimmed.contains("-->") { break }
                if isIndexLine(trimmed) {
                    let next = nextNonEmpty(lines, from: index + 1)
                    if next < lines.count && lines[next].contains("-->") { break }
                }
                textLines.append(candidate)
                index += 1
            }
            let raw = textLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            cueNumber += 1
            let alignmentInfo = SubtitleTextSanitizer.extractIntentionalAlignment(raw)
            let ass = SubtitleTextSanitizer.stripASSTags(alignmentInfo.cleaned, baseAlignment: alignmentInfo.alignment)
            let display = SubtitleTextSanitizer.stripHTMLTags(ass.text)
            guard !display.isEmpty else { continue }
            let cue = SubtitleCue(id: cueNumber,
                                  start: times.start,
                                  end: times.end,
                                  text: display,
                                  rawText: raw,
                                  position: ass.position,
                                  alignment: ass.alignment)
            cues.append(cue)
        }
        document.cues = cues
        if cues.isEmpty { document.warnings.append("SRT: no cues found") }
        return document
    }

    static func splitTimestampLine(_ line: String) -> (start: Double, end: Double)? {
        let components = line.components(separatedBy: "-->")
        guard components.count >= 2 else { return nil }
        guard let start = SubtitleTime.parseTimestamp(components[0]) else { return nil }
        let rightParts = components[1].trimmingCharacters(in: .whitespaces)
            .split(separator: " ", omittingEmptySubsequences: true)
        guard let first = rightParts.first, let end = SubtitleTime.parseClock(String(first)) else { return nil }
        return (start, end <= start ? start + max(0.5, end - start + 2) : end)
    }

    private static func isIndexLine(_ line: String) -> Bool {
        !line.isEmpty && line.allSatisfy { $0.isNumber }
    }

    private static func nextNonEmpty(_ lines: [String], from start: Int) -> Int {
        var index = start
        while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            index += 1
        }
        return index
    }
}

// MARK: - WebVTT

/// WebVTT parser: header metadata, cue identifiers, NOTE/STYLE/REGION blocks,
/// cue settings (align/line/position/size/vertical) and inline tags.
enum WebVTTParser {
    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .webVTT)
        let lines = text.components(separatedBy: "\n")
        var index = 0
        // Header
        if index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("WEBVTT") {
            let header = lines[index].trimmingCharacters(in: .whitespaces)
            let title = header.replacingOccurrences(of: "WEBVTT", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " -\t"))
            if !title.isEmpty { document.title = title }
            index += 1
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                let line = lines[index].trimmingCharacters(in: .whitespaces)
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces)
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    document.scriptInfo[key] = value
                }
                index += 1
            }
        }
        var cues: [SubtitleCue] = []
        var cueNumber = 0
        while index < lines.count {
            var line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty { index += 1; continue }
            if line.hasPrefix("NOTE") || line.hasPrefix("STYLE") || line.hasPrefix("REGION") {
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
                continue
            }
            var identifier = ""
            if !line.contains("-->") {
                identifier = line
                index += 1
                guard index < lines.count else { break }
                line = lines[index].trimmingCharacters(in: .whitespaces)
                guard line.contains("-->") else { continue }
            }
            guard let timing = parseTimingLine(line) else {
                document.warnings.append("WebVTT: malformed timing at line \(index + 1)")
                index += 1
                continue
            }
            index += 1
            var textLines: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty { index += 1; break }
                if candidate.contains("-->") { break }
                textLines.append(candidate)
                index += 1
            }
            let raw = textLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            var display = SubtitleTextSanitizer.stripHTMLTags(raw)
            display = display.replacingOccurrences(of: "\n\n", with: "\n")
            guard !display.isEmpty else { continue }
            cueNumber += 1
            var cue = SubtitleCue(id: cueNumber,
                                  start: timing.start,
                                  end: timing.end > timing.start ? timing.end : timing.start + 2,
                                  text: display,
                                  rawText: raw)
            cue.alignment = timing.alignment
            cue.position = timing.position
            if !identifier.isEmpty, identifier.allSatisfy({ $0.isNumber }) {
                cue.id = Int(identifier) ?? cueNumber
            }
            cues.append(cue)
        }
        document.cues = cues
        if cues.isEmpty { document.warnings.append("WebVTT: no cues found") }
        return document
    }

    private struct Timing {
        var start: Double
        var end: Double
        var alignment: Int
        var position: SubtitlePosition?
    }

    private static func parseTimingLine(_ line: String) -> Timing? {
        let components = line.components(separatedBy: "-->")
        guard components.count >= 2 else { return nil }
        guard let start = SubtitleTime.parseTimestamp(components[0]) else { return nil }
        let right = components[1].trimmingCharacters(in: .whitespaces)
        let tokens = right.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let first = tokens.first, let end = SubtitleTime.parseClock(first) else { return nil }
        var alignment = 2
        var position: SubtitlePosition?
        var positionX: Double?
        var positionY: Double?
        for token in tokens.dropFirst() {
            let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let value = parts[1].lowercased()
            switch key {
            case "align":
                switch value {
                case "start", "left": alignment = 1
                case "middle", "center": alignment = 2
                case "end", "right": alignment = 3
                default: break
                }
            case "position":
                let number = value.split(separator: ",").first.map(String.init)?
                    .replacingOccurrences(of: "%", with: "") ?? ""
                if let percent = Double(number) {
                    positionX = percent
                    alignment = alignmentForPercent(percent)
                }
            case "line":
                let number = value.split(separator: ",").first.map(String.init)?
                    .replacingOccurrences(of: "%", with: "") ?? ""
                if let lineNumber = Double(number) { positionY = lineNumber }
            default:
                break
            }
        }
        if let x = positionX {
            position = SubtitlePosition(x: x, y: positionY ?? 100, isRelative: true)
        }
        return Timing(start: start, end: end, alignment: alignment, position: position)
    }

    private static func alignmentForPercent(_ percent: Double) -> Int {
        if percent < 33 { return 1 }
        if percent > 66 { return 3 }
        return 2
    }
}
