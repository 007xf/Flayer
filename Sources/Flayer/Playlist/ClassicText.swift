import Foundation
import CoreFoundation

/// Shared text helpers for classic-style content.
///
/// Classic players embed localized strings inline in menus, playlists and extension
/// scripts using tags of the form {$CP949=Korean$}{$CP0=English$}.
/// Codepage tags map to language files (CP949 Korean, CP932 Japanese,
/// CP936 Simplified Chinese, CP950 Traditional Chinese, CP0 English/default).
public enum ClassicText {
    // MARK: L10n tags

    /// Codepage tag ("949", "932", "936", "950", "0") for the given language
    /// identifier (e.g. "ko", "ja", "zh-Hant"). Empty identifier uses the current locale, which follows the interface language.
    public static func languageCodepage(for identifier: String = "") -> String {
        let lang = identifier.isEmpty ? Locale.current.language.maximalIdentifier : identifier
        let lower = lang.lowercased()
        if lower.hasPrefix("ko") { return "949" }
        if lower.hasPrefix("ja") { return "932" }
        if lower.hasPrefix("zh") {
            // The script decides; without one, Taiwan, Hong Kong and Macao write Traditional Chinese.
            let parts = lower.split(whereSeparator: { $0 == "-" || $0 == "_" })
            if parts.contains("hant") { return "950" }
            if parts.contains("hans") { return "936" }
            return parts.contains(where: { ["tw", "hk", "mo"].contains($0) }) ? "950" : "936"
        }
        return "0"
    }

    private static let l10nPattern = try! NSRegularExpression(pattern: "\\{\\$(CP[0-9]+)=([\\s\\S]*?)\\$\\}")

    /// Resolves classic inline localization tags. Non-tag text is preserved.
    public static func resolve(_ raw: String, codepage: String? = nil) -> String {
        guard raw.contains("{$") else { return raw }
        let preferred = codepage ?? languageCodepage()
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let matches = l10nPattern.matches(in: raw, range: range)
        guard !matches.isEmpty else { return raw }

        var tags: [(key: String, value: String)] = []
        for match in matches {
            guard let keyRange = Range(match.range(at: 1), in: raw),
                  let valueRange = Range(match.range(at: 2), in: raw) else { continue }
            tags.append((String(raw[keyRange]), String(raw[valueRange])))
        }
        let tagOnly = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            == matches.compactMap { Range($0.range, in: raw).map { String(raw[$0]) } }.joined()
        if tagOnly {
            if let exact = tags.first(where: { $0.key == "CP" + preferred }) { return exact.value }
            if let english = tags.first(where: { $0.key == "CP0" }) { return english.value }
            return tags.first?.value ?? raw
        }
        var output = ""
        var last = raw.startIndex
        for match in matches {
            guard let full = Range(match.range, in: raw),
                  let keyRange = Range(match.range(at: 1), in: raw),
                  let valueRange = Range(match.range(at: 2), in: raw) else { continue }
            output += raw[last..<full.lowerBound]
            let key = String(raw[keyRange])
            if key == "CP" + preferred || (preferred == "0" && key == "CP0") {
                output += String(raw[valueRange])
            }
            last = full.upperBound
        }
        output += raw[last...]
        return output
    }

    // MARK: HTML

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}", "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}",
        "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "laquo": "\u{00AB}", "raquo": "\u{00BB}", "middot": "\u{00B7}", "bull": "\u{2022}",
        "deg": "\u{00B0}", "plusmn": "\u{00B1}", "times": "\u{00D7}", "divide": "\u{00F7}",
        "eacute": "\u{00E9}", "egrave": "\u{00E8}", "aacute": "\u{00E1}", "agrave": "\u{00E0}",
        "ouml": "\u{00F6}", "uuml": "\u{00FC}", "auml": "\u{00E4}", "szlig": "\u{00DF}",
        "ccedil": "\u{00E7}", "ntilde": "\u{00F1}", "oslash": "\u{00F8}", "aring": "\u{00E5}"
    ]

    /// Decodes named and numeric HTML entities (&amp;, &#39;, &#x2014;).
    public static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            guard let amp = text[index...].firstIndex(of: "&") else {
                output += text[index...]
                break
            }
            output += text[index..<amp]
            guard let semi = text[amp...].firstIndex(of: ";"), text.distance(from: amp, to: semi) <= 12 else {
                output.append("&")
                index = text.index(after: amp)
                continue
            }
            let body = String(text[text.index(after: amp)..<semi])
            if body.hasPrefix("#") {
                let numberPart = body.dropFirst()
                var value: UInt32?
                if numberPart.hasPrefix("x") || numberPart.hasPrefix("X") {
                    value = UInt32(numberPart.dropFirst(), radix: 16)
                } else {
                    value = UInt32(numberPart)
                }
                if let value, let scalar = Unicode.Scalar(value) {
                    output.unicodeScalars.append(scalar)
                } else {
                    output += "&" + body + ";"
                }
            } else if let replacement = namedEntities[body.lowercased()] {
                output += replacement
            } else {
                output += "&" + body + ";"
            }
            index = text.index(after: semi)
        }
        return output
    }

    private static let tagPattern = try! NSRegularExpression(pattern: "<[^>]+>", options: [.dotMatchesLineSeparators])

    /// Removes HTML tags, converts br/p to newlines and decodes entities.
    public static func stripHTMLTags(_ text: String) -> String {
        var working = text
        working = working.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        working = working.replacingOccurrences(of: "</p>", with: "\n", options: [.caseInsensitive])
        working = tagPattern.stringByReplacingMatches(in: working, range: NSRange(working.startIndex..<working.endIndex, in: working), withTemplate: "")
        return decodeHTMLEntities(working).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Text decoding

    /// Decodes a text file honoring BOMs, strict UTF-8 and (as a last resort)
    /// NSString encoding detection. Suitable for playlists and scripts.
    public static func decodeText(data: Data) -> String {
        if let text = decodeBOM(data) { return text }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        var converted: NSString?
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: suggestedEncodingRawValues(),
            .useOnlySuggestedEncodingsKey: false
        ]
        if NSString.stringEncoding(for: data, encodingOptions: options, convertedString: &converted, usedLossyConversion: nil) != 0,
           let converted {
            return converted as String
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes a text file with an explicit classic-style encoding preference
    /// ("auto", "utf-8", "utf-16", "cp949", "euc-kr", "gb18030", "big5", ...).
    public static func decodeText(data: Data, encodingPreference: String) -> String {
        let preference = encodingPreference.trimmingCharacters(in: .whitespaces).lowercased()
        if preference.isEmpty || preference == "auto" || preference == "default" { return decodeText(data: data) }
        if let encoding = textEncoding(named: preference), let text = String(data: data, encoding: encoding) {
            return text
        }
        return decodeText(data: data)
    }

    /// Maps classic / common encoding names to String.Encoding values.
    public static func textEncoding(named name: String) -> String.Encoding? {
        let key = name.lowercased().replacingOccurrences(of: "_", with: "-")
        switch key {
        case "utf-8", "utf8", "unicode-utf8": return .utf8
        case "utf-16", "utf16", "unicode": return .utf16
        case "utf-16le", "utf16le": return .utf16LittleEndian
        case "utf-16be", "utf16be": return .utf16BigEndian
        case "utf-32", "utf32": return .utf32
        case "ascii", "us-ascii": return .ascii
        case "iso-8859-1", "latin1", "cp1252", "windows-1252": return .windowsCP1252
        case "windows-1250", "cp1250": return .windowsCP1250
        case "windows-1251", "cp1251": return .windowsCP1251
        case "windows-1253", "cp1253": return .windowsCP1253
        case "windows-1254", "cp1254": return .windowsCP1254
        case "windows-1255", "cp1255": return .init(rawValue: 0x80000505)
        case "windows-1256", "cp1256": return .init(rawValue: 0x80000506)
        case "windows-1257", "cp1257": return .init(rawValue: 0x80000507)
        case "windows-1258", "cp1258": return .init(rawValue: 0x80000508)
        case "shift-jis", "shiftjis", "sjis", "cp932": return .shiftJIS
        case "euc-jp", "eucjp": return .japaneseEUC
        case "big5", "cp950": return .init(rawValue: 0x80000A03)
        case "gb18030": return .init(rawValue: 0x80000632)
        case "gbk", "gb2312", "cp936": return .init(rawValue: 0x80000631)
        case "euc-kr", "euckr", "cp949", "ks-c-5601", "uhc": return .init(rawValue: 0x80000422)
        case "macroman", "mac-roman": return .macOSRoman
        case "cp437", "dos-437": return .init(rawValue: 0x80000400)
        default: return nil
        }
    }

    /// Human readable name for a String.Encoding (used by the subtitle settings UI).
    public static func encodingDisplayName(_ encoding: String.Encoding) -> String {
        switch encoding {
        case .utf8: return "utf-8"
        case .utf16: return "utf-16"
        case .utf16LittleEndian: return "utf-16le"
        case .utf16BigEndian: return "utf-16be"
        case .utf32: return "utf-32"
        case .utf32LittleEndian: return "utf-32le"
        case .utf32BigEndian: return "utf-32be"
        case .ascii: return "ascii"
        case .isoLatin1: return "iso-8859-1"
        case .windowsCP1250: return "windows-1250"
        case .windowsCP1251: return "windows-1251"
        case .windowsCP1252: return "windows-1252"
        case .windowsCP1253: return "windows-1253"
        case .windowsCP1254: return "windows-1254"
        case .shiftJIS: return "shift-jis"
        case .japaneseEUC: return "euc-jp"
        case .macOSRoman: return "macroman"
        default:
            switch encoding.rawValue {
            case 0x80000422: return "cp949"
            case 0x80000631: return "gbk"
            case 0x80000632: return "gb18030"
            case 0x80000A03: return "big5"
            case 0x80000505: return "windows-1255"
            case 0x80000506: return "windows-1256"
            case 0x80000507: return "windows-1257"
            case 0x80000508: return "windows-1258"
            case 0x80000400: return "cp437"
            default: return String(format: "0x%08X", encoding.rawValue)
            }
        }
    }

    private static func suggestedEncodingRawValues() -> [UInt] {
        var encodings: [String.Encoding] = [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian]
        let extras: [String] = ["cp949", "gb18030", "big5", "shift-jis", "euc-jp", "windows-1251", "windows-1252"]
        for name in extras {
            if let encoding = textEncoding(named: name) { encodings.append(encoding) }
        }
        return encodings.map(\.rawValue)
    }

    private static func decodeBOM(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) {
            return String(data: data.dropFirst(4), encoding: .utf32LittleEndian)
        }
        if bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            return String(data: data.dropFirst(4), encoding: .utf32BigEndian)
        }
        if bytes.starts(with: [0xFF, 0xFE]) {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        }
        if bytes.starts(with: [0xFE, 0xFF]) {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        }
        return nil
    }
}
