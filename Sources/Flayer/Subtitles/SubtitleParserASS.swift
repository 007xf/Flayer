import Foundation

/// ASS (Advanced SubStation Alpha) and SSA (SubStation Alpha) parser.
///
/// Recovered fields: [Script Info] (PlayResX/Y, Title, ScriptType, WrapStyle,
/// ScaledBorderAndShadow), [V4+ Styles]/[V4 Styles] style tables and [Events]
/// Dialogue/Comment lines with Layer, Style, Name, margins, Effect and Text.
/// The Text field keeps commas; override blocks are parsed for \pos, \move,
/// \an/\a alignment, karaoke and vector drawing detection.
enum ASSubtitleParser {
    static func parse(_ text: String, format: SubtitleFormat) -> SubtitleDocument {
        var document = SubtitleDocument(format: format)
        var section = ""
        var styleFieldNames: [String] = []
        var eventFieldNames: [String] = []
        var styles: [SubtitleStyle] = []
        var cues: [SubtitleCue] = []
        var isSSAv4 = format == .ssa
        var droppedDrawings = 0

        var lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let rawLine = lines[index]
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            index += 1
            if line.isEmpty || line.hasPrefix(";") || line.hasPrefix("!:") { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).lowercased()
                if section.contains("v4+ styles") { isSSAv4 = false }
                if section.contains("v4 styles") && !section.contains("v4+") { isSSAv4 = true }
                if section == "events" {
                    eventFieldNames = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
                }
                continue
            }

            let lower = line.lowercased()
            if lower.hasPrefix("scripttype:") {
                if lower.contains("v4.00+") { isSSAv4 = false }
                document.scriptInfo["ScriptType"] = payload(line) ?? ""
                continue
            }
            if lower.hasPrefix("playresx:") {
                document.playResX = Double(payload(line) ?? "") ?? 0
                document.scriptInfo["PlayResX"] = payload(line) ?? ""
                continue
            }
            if lower.hasPrefix("playresy:") {
                document.playResY = Double(payload(line) ?? "") ?? 0
                document.scriptInfo["PlayResY"] = payload(line) ?? ""
                continue
            }
            if lower.hasPrefix("title:") {
                document.title = payload(line) ?? ""
                continue
            }

            if section.contains("styles") {
                if lower.hasPrefix("format:") {
                    styleFieldNames = (payload(line) ?? "").components(separatedBy: ",")
                        .map { normalize($0) }
                } else if lower.hasPrefix("style:") {
                    let values = splitFields(payload(line) ?? "", count: max(styleFieldNames.count, 1))
                    var style = SubtitleStyle()
                    if styleFieldNames.isEmpty {
                        styleFieldNames = defaultSSAFieldNames(v4Plus: !isSSAv4)
                    }
                    for (fieldIndex, name) in styleFieldNames.enumerated() where fieldIndex < values.count {
                        applyStyleField(&style, key: name, value: values[fieldIndex], isSSAv4: isSSAv4)
                    }
                    if style.name.isEmpty { style.name = "Default" }
                    styles.append(style)
                }
                continue
            }

            if section == "events" {
                if lower.hasPrefix("format:") {
                    eventFieldNames = (payload(line) ?? "").components(separatedBy: ",").map { normalize($0) }
                    continue
                }
                let isDialogue = lower.hasPrefix("dialogue:")
                let isComment = lower.hasPrefix("comment:")
                guard isDialogue || isComment else { continue }
                let values = splitFields(payload(line) ?? "", count: max(eventFieldNames.count, 10))
                if eventFieldNames.isEmpty {
                    eventFieldNames = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
                }
                var fields: [String: String] = [:]
                for (fieldIndex, name) in eventFieldNames.enumerated() where fieldIndex < values.count {
                    fields[name] = values[fieldIndex]
                }
                guard let start = SubtitleTime.parseClock(fields["start"] ?? ""),
                      let end = SubtitleTime.parseClock(fields["end"] ?? "") else {
                    document.warnings.append("ASS: malformed Dialogue timestamp")
                    continue
                }
                let styleName = fields["style"] ?? "Default"
                let baseStyle = styles.first { $0.name.caseInsensitiveCompare(styleName) == .orderedSame } ?? SubtitleStyle()
                let rawText = fields["text"] ?? ""
                let parsed = SubtitleTextSanitizer.stripASSTags(rawText, baseAlignment: baseStyle.alignment)
                if parsed.isDrawing {
                    droppedDrawings += 1
                    continue
                }
                let display = parsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !display.isEmpty || parsed.isKaraoke else { continue }
                var cue = SubtitleCue(start: start,
                                      end: end > start ? end : start + 2,
                                      text: display,
                                      rawText: rawText,
                                      styleName: styleName,
                                      actor: fields["name"] ?? "",
                                      layer: Int(fields["layer"] ?? "") ?? 0,
                                      position: parsed.position,
                                      alignment: parsed.alignment,
                                      marginLeft: Double(fields["marginl"] ?? "") ?? 0,
                                      marginRight: Double(fields["marginr"] ?? "") ?? 0,
                                      marginVertical: Double(fields["marginv"] ?? "") ?? 0,
                                      isComment: isComment,
                                      isKaraoke: parsed.isKaraoke,
                                      isDrawing: parsed.isDrawing)
                cue.id = cues.count
                cues.append(cue)
            }
        }

        if droppedDrawings > 0 {
            document.warnings.append("ASS: skipped \(droppedDrawings) vector drawing cue(s); ASS drawings need the libass renderer")
        }
        if styles.isEmpty {
            styles = [SubtitleStyle.fallback]
        }
        // Resolve the default style to Default/fallback when absent.
        if !styles.contains(where: { $0.name.caseInsensitiveCompare("Default") == .orderedSame }) {
            styles.insert(SubtitleStyle(name: "Default"), at: 0)
        }
        document.styles = styles
        document.cues = cues.enumerated().sorted { lhs, rhs in
            if lhs.element.start == rhs.element.start { return lhs.offset < rhs.offset }
            return lhs.element.start < rhs.element.start
        }.enumerated().map { offset, pair in
            var cue = pair.element
            cue.id = offset
            return cue
        }
        if cues.isEmpty { document.warnings.append("ASS/SSA: no Dialogue lines found") }
        return document
    }

    // MARK: Field helpers

    private static func normalize(_ field: String) -> String {
        field.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "")
    }

    private static func payload(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        return String(line[line.index(after: colon)...])
    }

    private static func splitFields(_ text: String, count: Int) -> [String] {
        text.split(separator: ",", maxSplits: max(0, count - 1), omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
    }

    private static func defaultSSAFieldNames(v4Plus: Bool) -> [String] {
        if v4Plus {
            return ["name", "fontname", "fontsize", "primarycolour", "secondarycolour", "outlinecolour", "backcolour",
                    "bold", "italic", "underline", "strikeout", "scalex", "scaley", "spacing", "angle",
                    "borderstyle", "outline", "shadow", "alignment", "marginl", "marginr", "marginv", "encoding"]
        }
        return ["name", "fontname", "fontsize", "primarycolour", "secondarycolour", "tertiarycolour", "backcolour",
                "bold", "italic", "borderstyle", "outline", "shadow", "alignment", "marginl", "marginr", "marginv",
                "alphalevel", "encoding"]
    }

    private static func applyStyleField(_ style: inout SubtitleStyle, key: String, value: String, isSSAv4: Bool) {
        switch key {
        case "name": style.name = value.isEmpty ? "Default" : value
        case "fontname": style.fontName = value.isEmpty ? "Arial" : value
        case "fontsize": style.fontSize = Double(value) ?? style.fontSize
        case "primarycolour": style.primaryColor = SubtitleColor(ass: value)
        case "secondarycolour": style.secondaryColor = SubtitleColor(ass: value)
        case "outlinecolour", "tertiarycolour": style.outlineColor = SubtitleColor(ass: value)
        case "backcolour": style.backColor = SubtitleColor(ass: value)
        case "bold": style.bold = isTruthy(value)
        case "italic": style.italic = isTruthy(value)
        case "underline": style.underline = isTruthy(value)
        case "strikeout": style.strikeOut = isTruthy(value)
        case "scalex": style.scaleX = Double(value) ?? style.scaleX
        case "scaley": style.scaleY = Double(value) ?? style.scaleY
        case "spacing": style.spacing = Double(value) ?? style.spacing
        case "angle": style.angle = Double(value) ?? style.angle
        case "borderstyle": style.borderStyle = Int(value) ?? style.borderStyle
        case "outline": style.outline = Double(value) ?? style.outline
        case "shadow": style.shadow = Double(value) ?? style.shadow
        case "alignment":
            if let raw = Int(value) {
                style.alignment = isSSAv4 ? (legacyAlignment(raw) ?? 2) : max(1, min(9, raw))
            }
        case "marginl": style.marginLeft = Double(value) ?? style.marginLeft
        case "marginr": style.marginRight = Double(value) ?? style.marginRight
        case "marginv": style.marginVertical = Double(value) ?? style.marginVertical
        case "encoding": style.encoding = Int(value) ?? style.encoding
        default: break
        }
    }

    private static func isTruthy(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower == "1" || lower == "-1" || lower == "true" || lower == "yes"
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
}
