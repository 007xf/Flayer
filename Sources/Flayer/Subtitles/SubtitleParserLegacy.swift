import Foundation

// MARK: - SAMI (SMI)

/// Microsoft SAMI parser. Cues are driven by <SYNC Start=ms> tags; language is
/// carried by the class attribute (<P Class=KRCC>) which mirrors the classic
/// SAMI multi-language subtitle tracks.
enum SAMIParser {
    private static let syncRegex = try? NSRegularExpression(pattern: "<sync\\b[^>]*?start\\s*=\\s*[\"']?(-?\\d+)[\"']?[^>]*>", options: [.caseInsensitive])
    private static let classAttribute = try? NSRegularExpression(pattern: "<p\\b[^>]*?class\\s*=\\s*[\"']?([^\"'>\\s]+)", options: [.caseInsensitive])

    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .sami)
        guard let regex = syncRegex else {
            document.warnings.append("SAMI: parser initialization failed")
            return document
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else {
            document.warnings.append("SAMI: no SYNC tags found")
            return document
        }
        var rawCues: [(start: Double, class: String, body: String)] = []
        for (position, match) in matches.enumerated() {
            guard let startRange = Range(match.range(at: 1), in: text),
                  let startMs = Double(text[startRange]) else { continue }
            let bodyStart = match.range.location + match.range.length
            let bodyEnd = position + 1 < matches.count ? matches[position + 1].range.location : nsText.length
            guard bodyEnd >= bodyStart else { continue }
            let bodyRange = NSRange(location: bodyStart, length: bodyEnd - bodyStart)
            let body = nsText.substring(with: bodyRange)
            var className = ""
            if let classRegex = classAttribute,
               let classMatch = classRegex.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)),
               let classRange = Range(classMatch.range(at: 1), in: body) {
                className = String(body[classRange]).uppercased()
            }
            rawCues.append((startMs / 1000, className, body))
        }
        var cues: [SubtitleCue] = []
        var languages = Set<String>()
        for (index, item) in rawCues.enumerated() {
            let display = SubtitleTextSanitizer.stripHTMLTags(item.body)
            if !item.class.isEmpty { languages.insert(item.class) }
            guard !display.isEmpty else { continue }
            let end = index + 1 < rawCues.count ? rawCues[index + 1].start : item.start + 3
            let cue = SubtitleCue(start: item.start,
                                  end: max(end, item.start + 0.5),
                                  text: display,
                                  rawText: item.body,
                                  styleName: item.class)
            cues.append(cue)
        }
        document.styles = languages.sorted().map { name in
            var style = SubtitleStyle(name: name)
            style.fontName = "Arial"
            return style
        }
        document.cues = cues
        if cues.isEmpty { document.warnings.append("SAMI: no readable cues") }
        return document
    }
}

// MARK: - MicroDVD (SUB)

/// MicroDVD parser: {startFrame}{endFrame}text with | line breaks and optional
/// FPS header line (the first line of the file usually holds the frame rate).
enum MicroDVDParser {
    private static let frameLine = try? NSRegularExpression(pattern: "^\\{(\\d+)\\}\\{(\\d+)\\}(.*)$")

    static let defaultFPS = 23.976

    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .microDVD)
        let lines = text.components(separatedBy: "\n")
        var fps = defaultFPS
        var cues: [SubtitleCue] = []
        var consumedFPSLine = false
        guard let regex = frameLine else { return document }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let nsLine = trimmed as NSString
            guard let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)) else { continue }
            let startFrame = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
            let endFrame = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
            let textValue = nsLine.substring(with: match.range(at: 3))
            if !consumedFPSLine, startFrame <= 2, endFrame <= 2, let candidate = Double(textValue.trimmingCharacters(in: .whitespaces)), (10...60).contains(candidate) {
                fps = candidate
                consumedFPSLine = true
                continue
            }
            let display = SubtitleTextSanitizer.stripMicroDVDCodes(textValue).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            let start = startFrame / fps
            let end = max(endFrame / fps, start + 0.2)
            cues.append(SubtitleCue(start: start, end: end, text: display, rawText: textValue))
        }
        document.cues = cues
        document.scriptInfo["FPS"] = String(fps)
        return document
    }
}

// MARK: - MPL2

/// MPL2 parser: [start][end]text, times in deciseconds, | for line breaks,
/// /word/ for italics.
enum MPL2Parser {
    private static let cueLine = try? NSRegularExpression(pattern: "^\\[(-?\\d+)\\]\\[(-?\\d+)\\](.*)$")

    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .mpl2)
        guard let regex = cueLine else { return document }
        var cues: [SubtitleCue] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let nsLine = trimmed as NSString
            guard let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)) else { continue }
            let start = (Double(nsLine.substring(with: match.range(at: 1))) ?? 0) / 10
            let end = (Double(nsLine.substring(with: match.range(at: 2))) ?? 0) / 10
            var display = nsLine.substring(with: match.range(at: 3)).replacingOccurrences(of: "|", with: "\n")
            display = display.replacingOccurrences(of: "/", with: "")
            display = SubtitleTextSanitizer.stripHTMLTags(display)
            guard !display.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: max(end, start + 0.2), text: display, rawText: nsLine.substring(with: match.range(at: 3))))
        }
        document.cues = cues
        return document
    }
}

// MARK: - TMP

/// TMP Player parser: HH:MM:SS:Text or MM:SS:Text, end time implied by the
/// next line. Lines without a timestamp continue the previous cue.
enum TMPParser {
    private static let longRegex = try? NSRegularExpression(pattern: "^(\\d{1,2}):(\\d{1,2}):(\\d{1,2})[:,](.*)$")
    private static let shortRegex = try? NSRegularExpression(pattern: "^(\\d{1,2}):(\\d{1,2})[:,](.*)$")

    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .tmp)
        struct Raw {
            var start: Double
            var text: String
            var raw: String
        }
        var raws: [Raw] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let nsLine = trimmed as NSString
            if let regex = longRegex,
               let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)) {
                let hours = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let minutes = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                let seconds = Double(nsLine.substring(with: match.range(at: 3))) ?? 0
                let body = nsLine.substring(with: match.range(at: 4))
                raws.append(Raw(start: hours * 3600 + minutes * 60 + seconds, text: body, raw: trimmed))
            } else if let regex = shortRegex,
                      let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)) {
                let minutes = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let seconds = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                let body = nsLine.substring(with: match.range(at: 3))
                raws.append(Raw(start: minutes * 60 + seconds, text: body, raw: trimmed))
            } else if !raws.isEmpty {
                raws[raws.count - 1].text += "\n" + trimmed
                raws[raws.count - 1].raw += "\n" + trimmed
            }
        }
        var cues: [SubtitleCue] = []
        for (index, item) in raws.enumerated() {
            let display = SubtitleTextSanitizer.stripHTMLTags(item.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            let end: Double
            if index + 1 < raws.count {
                end = max(raws[index + 1].start, item.start + 0.3)
            } else {
                end = item.start + 3
            }
            cues.append(SubtitleCue(start: item.start, end: end, text: display, rawText: item.raw))
        }
        document.cues = cues
        return document
    }
}

// MARK: - SubViewer

/// SubViewer 1/2 parser (.sub files with comma-separated time ranges, commonly
/// confused with MicroDVD by extension alone).
enum SubViewerParser {
    private static let formatSignature = try? NSRegularExpression(pattern: "(?m)^\\d{1,2}:\\d{2}:\\d{2}[.,]\\d{2},\\d{1,2}:\\d{2}:\\d{2}[.,]\\d{2}")
    private static let timeRange = try? NSRegularExpression(pattern: "^(\\d{1,2}:\\d{2}:\\d{2}[.,]\\d{2}),(\\d{1,2}:\\d{2}:\\d{2}[.,]\\d{2})$")

    static func looksLikeSubViewer(_ text: String) -> Bool {
        if text.lowercased().contains("[information]") { return true }
        return formatSignature?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .subViewer)
        guard let regex = timeRange else { return document }
        var cues: [SubtitleCue] = []
        let lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1
            if line.isEmpty || line.hasPrefix("[") { continue }
            let nsLine = line as NSString
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else { continue }
            guard let start = SubtitleTime.parseClock(nsLine.substring(with: match.range(at: 1))),
                  let end = SubtitleTime.parseClock(nsLine.substring(with: match.range(at: 2))) else { continue }
            var textLines: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty { index += 1; break }
                if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("[") { break }
                textLines.append(candidate)
                index += 1
            }
            let raw = textLines.joined(separator: "\n")
            let display = SubtitleTextSanitizer.stripHTMLTags(raw.replacingOccurrences(of: "[br]", with: "\n", options: .caseInsensitive))
            guard !display.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: max(end, start + 0.3), text: display, rawText: raw))
        }
        document.cues = cues
        return document
    }
}

// MARK: - YouTube XML / TTML

/// YouTube timed-text XML (<transcript><text start dur>) plus basic TTML
/// (<tt><p begin end>), which the classic media parse extensions
/// produce for auto-generated subtitles.
enum YouTubeXMLParser {
    private static let textElement = try? NSRegularExpression(pattern: "<text\\b([^>]*)>([\\s\\S]*?)</text>", options: [.caseInsensitive])
    private static let paragraph = try? NSRegularExpression(pattern: "<p\\b([^>]*)>([\\s\\S]*?)</p>", options: [.caseInsensitive])

    static func parse(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .youTubeXML)
        if text.lowercased().contains("<transcript") || text.lowercased().contains("<text") {
            document = parseTranscriptXML(text)
        } else {
            document = parseTTML(text)
        }
        return document
    }

    private static func parseTranscriptXML(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .youTubeXML)
        guard let regex = textElement else { return document }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var cues: [SubtitleCue] = []
        for match in matches {
            let attributes = nsText.substring(with: match.range(at: 1))
            let body = nsText.substring(with: match.range(at: 2))
            guard let start = attributeValue(.start, in: attributes).flatMap(Double.init) else { continue }
            let duration = attributeValue(.dur, in: attributes).flatMap(Double.init)
            let display = SubtitleTextSanitizer.stripHTMLTags(body)
            guard !display.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: start + (duration ?? 0), text: display, rawText: body))
        }
        for index in cues.indices where cues[index].end <= cues[index].start {
            let nextStart = index + 1 < cues.count ? cues[index + 1].start : cues[index].start + 3
            cues[index].end = max(nextStart, cues[index].start + 0.5)
        }
        document.cues = cues
        return document
    }

    private static func parseTTML(_ text: String) -> SubtitleDocument {
        var document = SubtitleDocument(format: .youTubeXML)
        guard let regex = paragraph else { return document }
        let nsText = text as NSString
        var cues: [SubtitleCue] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            let attributes = nsText.substring(with: match.range(at: 1))
            let body = nsText.substring(with: match.range(at: 2))
            guard let beginText = attributeValue(.begin, in: attributes) ?? attributeValue(.t, in: attributes),
                  let start = parseTTMLTime(beginText) else { continue }
            var end: Double?
            if let endText = attributeValue(.end, in: attributes) { end = parseTTMLTime(endText) }
            if end == nil, let durationText = attributeValue(.dur, in: attributes) { end = parseTTMLTime(durationText).map { start + $0 } }
            let display = SubtitleTextSanitizer.stripHTMLTags(body)
            guard !display.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: end ?? start + 3, text: display, rawText: body))
        }
        document.cues = cues
        return document
    }

    // Whitespace/start of attribute string is required: "data-start" is not "start".
    private enum Attribute: String, CaseIterable { case start, dur, begin, t, end }
    private static let attrRegex: [Attribute: NSRegularExpression] = Dictionary(uniqueKeysWithValues:
        Attribute.allCases.compactMap { attr in
            (try? NSRegularExpression(pattern: #"(?:^|\s)"# + attr.rawValue + #"\s*=\s*["']([^"']*)["']"#,
                                      options: [.caseInsensitive])).map { (attr, $0) }
        }
    )

    private static func attributeValue(_ name: Attribute, in attributes: String) -> String? {
        guard let regex = attrRegex[name] else { return nil }
        let nsAttributes = attributes as NSString
        guard let match = regex.firstMatch(in: attributes, range: NSRange(location: 0, length: nsAttributes.length)) else { return nil }
        return nsAttributes.substring(with: match.range(at: 1))
    }

    private static func parseTTMLTime(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix("ms") { return Double(trimmed.dropLast(2)).map { $0 / 1000 } }
        if trimmed.hasSuffix("s") { return Double(trimmed.dropLast()) }
        if trimmed.hasSuffix("f") { return Double(trimmed.dropLast()).map { $0 / 25 } }
        return SubtitleTime.parseClock(trimmed)
    }
}
