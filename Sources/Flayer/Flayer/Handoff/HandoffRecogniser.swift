import Foundation

/// Recognises magnet links, `.torrent` files and cloud share links. Pure: no AppKit, no network, no state.
enum HandoffRecogniser {
    /// Longest magnet link taken, in UTF-8 bytes. A longer one is not recognised (it cannot be cut without changing it).
    static let maximumLinkBytes = 8 * 1024
    /// Most items returned for one text.
    static let maximumItems = 20
    /// Longest `dn` name kept for display, in characters.
    static let maximumNameLength = 120
    /// Only this much of a text is searched.
    static let maximumTextBytes = 256 * 1024
    /// Bytes read from a file to decide whether it is bencoded.
    static let sniffLength = 64
    /// The host share links must be on.
    static let shareHost = "pan.quark.cn"

    // MARK: Text

    /// Keep each occurrence until it has its own code and the splitter knows which lines it consumed.
    struct Occurrence {
        let position: Int
        let item: HandoffItem
        var takesNextLine = false
    }

    static func occurrences(in text: String, cloudAvailable: Bool) -> [Occurrence] {
        // One scalar of lookahead distinguishes an exact fit from the middle of a line.
        var scalars = Array(text.unicodeScalars.prefix(maximumTextBytes + 1))
        if scalars.count > maximumTextBytes {
            guard let boundary = scalars.lastIndex(where: isNewline) else { return [] }
            scalars.removeSubrange(boundary...)
        }
        if scalars.isEmpty { return [] }
        var found = magnets(in: scalars).map { Occurrence(position: $0.0, item: .magnet($0.1)) }
        if cloudAvailable { found.append(contentsOf: shareLinks(in: scalars)) }
        found.sort { $0.position < $1.position }
        return found
    }

    /// In input order, coalescing repeats unless their extraction codes conflict.
    static func recognise(in text: String, cloudAvailable: Bool) -> [HandoffItem] {
        let found = occurrences(in: text, cloudAvailable: cloudAvailable)
        return Array(uniqued(found.map(\.item)).prefix(maximumItems))
    }

    /// The first magnet link in `text`, for callers that only need to know whether there is one.
    static func firstMagnet(in text: String) -> HandoffMagnet? {
        for item in recognise(in: text, cloudAvailable: false) {
            if case .magnet(let magnet) = item { return magnet }
        }
        return nil
    }

    /// Whether `text` holds something that starts like a magnet link (`magnet:?` where a link may start), valid or not.
    /// Such a text is never opened as a web address: the tracker addresses inside it are not links to play.
    static func mentionsMagnet(in text: String) -> Bool {
        let scalars = Array(text.unicodeScalars.prefix(maximumTextBytes))
        var index = 0
        while index + magnetPrefix.count <= scalars.count {
            if matchesPrefix(scalars, at: index), mayStartLink(after: index > 0 ? scalars[index - 1] : nil) { return true }
            index += 1
        }
        return false
    }

    // MARK: Magnet links

    private static let magnetPrefix = Array("magnet:?".unicodeScalars)

    /// Characters that end a link inside prose: white space, controls, quotation marks, angle brackets and CJK or full-width punctuation.
    /// An apostrophe is valid inside a link (`dn=Don't+Stop`), so it ends one only when the link was opened by an apostrophe.
    private static func endsLink(_ scalar: Unicode.Scalar, openedBy opener: Unicode.Scalar?) -> Bool {
        if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control { return true }
        switch scalar {
        case "'": return opener == "'"
        case "\"", "<", ">", "`", "\\", "|": return true
        case "，", "。", "！", "？", "；", "：", "、", "（", "）", "「", "」", "『", "』", "【", "】", "《", "》", "〈", "〉",  // l10n-ignore
             "“", "”", "‘", "’", "…", "｜", "［", "］", "｛", "｝", "　":  // l10n-ignore
            return true
        default: return false
        }
    }

    /// Whether a link may start right after `previous`: at the start of the text, after white space, after any non-ASCII character,
    /// or after some ASCII punctuation. Not after a letter, a digit or one of `= / & ? # % . _ - + @ ~`, which would make it part of a longer address.
    private static func mayStartLink(after previous: Unicode.Scalar?) -> Bool {
        guard let previous else { return true }
        if previous.value >= 0x80 { return true }
        if previous.properties.isWhitespace { return true }
        return "([{<\"',;:|".unicodeScalars.contains(previous)
    }

    private static func magnets(in scalars: [Unicode.Scalar]) -> [(Int, HandoffMagnet)] {
        var result: [(Int, HandoffMagnet)] = []
        let count = scalars.count, prefixCount = magnetPrefix.count
        var index = 0
        while index + prefixCount <= count {
            guard matchesPrefix(scalars, at: index) else { index += 1; continue }
            guard mayStartLink(after: index > 0 ? scalars[index - 1] : nil) else { index += prefixCount; continue }
            var end = index + prefixCount
            let opener = index > 0 ? scalars[index - 1] : nil
            // Magnet URIs use percent-encoded non-ASCII display names. Unescaped non-ASCII starts surrounding prose;
            // do not make that character, or whatever follows it, part of the hash/query passed to another application.
            while end < count, scalars[end].isASCII, !endsLink(scalars[end], openedBy: opener) { end += 1 }
            let stop = endBeforePunctuation(scalars[(index + prefixCount)..<end])
            var text = String.UnicodeScalarView()
            text.append(contentsOf: scalars[index..<stop])
            let link = String(text)
            if let magnet = parseMagnet(link) { result.append((index, magnet)) }
            index = max(end, index + prefixCount)
        }
        return result
    }

    /// Sentence punctuation and unmatched closers are prose. A balanced pair can belong to a query.
    private static func endBeforePunctuation(_ body: ArraySlice<Unicode.Scalar>) -> Int {
        var stop = body.endIndex
        guard let last = body.last, ".,;:!?)]}".unicodeScalars.contains(last) else { return stop }
        var balance: [Unicode.Scalar: Int] = [:]
        for scalar in body where "()[]{}".unicodeScalars.contains(scalar) { balance[scalar, default: 0] += 1 }
        while stop > body.startIndex {
            let last = body[stop - 1]
            if ".,;:!?".unicodeScalars.contains(last) { stop -= 1; continue }
            guard let open = opening(of: last), balance[last, default: 0] > balance[open, default: 0] else { break }
            balance[last, default: 0] -= 1
            stop -= 1
        }
        return stop
    }

    private static func opening(of closer: Unicode.Scalar) -> Unicode.Scalar? {
        switch closer {
        case ")": return "("
        case "]": return "["
        case "}": return "{"
        default: return nil
        }
    }

    private static func lowerASCII(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        scalar.value >= 0x41 && scalar.value <= 0x5A ? Unicode.Scalar(scalar.value + 0x20) ?? scalar : scalar
    }

    private static func matchesPrefix(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        for (offset, expected) in magnetPrefix.enumerated() where lowerASCII(scalars[index + offset]) != expected { return false }
        return true
    }

    /// A single magnet link (nothing else in the string). Nil when it has no valid `xt`, or is over the length cap.
    static func parseMagnet(_ link: String) -> HandoffMagnet? {
        guard link.utf8.count <= maximumLinkBytes, link.utf8.count > magnetPrefix.count,
              Array(link.unicodeScalars.prefix(magnetPrefix.count)).map(lowerASCII) == magnetPrefix else { return nil }
        let query = link.dropFirst(magnetPrefix.count)
        var hashes: [String] = [], name: String?
        for part in query.split(separator: "&", omittingEmptySubsequences: true) {
            guard let equals = part.firstIndex(of: "=") else { continue }
            let key = part[..<equals].lowercased()
            let value = String(part[part.index(after: equals)...])
            if key == "xt" || (key.hasPrefix("xt.") && key.dropFirst(3).allSatisfy(\.isASCIINumber) && key.count > 3) {
                if let hash = parseExactTopic(value) { hashes.append(hash) }
            } else if key == "dn", name == nil {
                name = cleanedDisplayName(fromQueryValue: value)
            }
        }
        guard !hashes.isEmpty else { return nil }
        return HandoffMagnet(link: link, hashes: hashes, displayName: name)
    }

    /// `urn:btih:` + 40 hex digits or 32 base32 characters, or `urn:btmh:` + a hex multihash (SHA-256: `1220` + 64 hex digits).
    /// Returns the normalised identity, nil for anything else.
    static func parseExactTopic(_ value: String) -> String? {
        let lowered = value.lowercased()
        if lowered.hasPrefix("urn:btih:") {
            let hash = String(value.dropFirst("urn:btih:".count))
            if hash.utf8.count == 40, hash.utf8.allSatisfy(\.isASCIIHex) { return "btih:" + hash.lowercased() }
            if hash.utf8.count == 32, let hex = base32Hex(hash) { return "btih:" + hex }
            return nil
        }
        if lowered.hasPrefix("urn:btmh:") {
            let hash = String(value.dropFirst("urn:btmh:".count)).lowercased()
            if hash.utf8.count == 68, hash.hasPrefix("1220"), hash.utf8.allSatisfy(\.isASCIIHex) { return "btmh:" + hash }
        }
        return nil
    }

    /// Decodes 32 base32 characters (RFC 4648 alphabet, either case) to 40 lower-case hex digits; nil when a character is outside the alphabet.
    private static func base32Hex(_ text: String) -> String? {
        var bits = 0, buffer = 0
        var bytes: [UInt8] = []
        for byte in text.utf8 {
            let value: Int
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): value = Int(byte) - Int(UInt8(ascii: "A"))
            case UInt8(ascii: "a")...UInt8(ascii: "z"): value = Int(byte) - Int(UInt8(ascii: "a"))
            case UInt8(ascii: "2")...UInt8(ascii: "7"): value = Int(byte) - Int(UInt8(ascii: "2")) + 26
            default: return nil
            }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 0xFF))
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Percent-decodes a `dn` value ("+" is a space) and cleans it for display: control characters and bidirectional
    /// formatting characters removed, white space collapsed, at most `maximumNameLength` characters. Nil when nothing is left.
    static func cleanedDisplayName(fromQueryValue value: String) -> String? {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return cleanedDisplayName(spaced.removingPercentEncoding ?? spaced)
    }

    static func cleanedDisplayName(_ text: String) -> String? {
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = false
        for scalar in text.unicodeScalars {
            if isDisplayHazard(scalar) { continue }
            if scalar.properties.isWhitespace {
                if !lastWasSpace { scalars.append(" ") }
                lastWasSpace = true
            } else {
                scalars.append(scalar)
                lastWasSpace = false
            }
        }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maximumNameLength { return trimmed }
        return String(trimmed.prefix(maximumNameLength - 1)) + "…"
    }

    /// Control characters, the bidirectional embedding, override and isolate characters and marks, zero-width and other invisible format characters.
    private static func isDisplayHazard(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned: return true
        default: break
        }
        switch scalar.value {
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x206F, 0xFEFF: return true
        default: return false
        }
    }

    // MARK: Share links

    private static let sharePrefix = Array("https://\(shareHost)/s/".unicodeScalars)

    /// Commas and semicolons are legal query characters. Only split before another link.
    private static func startsLink(_ tail: ArraySlice<Unicode.Scalar>) -> Bool {
        tail.starts(with: "https://".unicodeScalars, by: { lowerASCII($0) == $1 })
            || tail.starts(with: "http://".unicodeScalars, by: { lowerASCII($0) == $1 })
            || tail.starts(with: magnetPrefix, by: { lowerASCII($0) == $1 })
    }

    private static func shareLinks(in scalars: [Unicode.Scalar]) -> [Occurrence] {
        var result: [Occurrence] = []
        let count = scalars.count, prefixCount = sharePrefix.count
        var index = 0
        while index + prefixCount <= count {
            var matches = true
            for (offset, expected) in sharePrefix.enumerated() where lowerASCII(scalars[index + offset]) != expected {
                matches = false
                break
            }
            guard matches, mayStartLink(after: index > 0 ? scalars[index - 1] : nil) else { index += 1; continue }
            var idEnd = index + prefixCount
            while idEnd < count, scalars[idEnd].isASCIILetterOrDigit || scalars[idEnd] == "-" || scalars[idEnd] == "_" { idEnd += 1 }
            guard idEnd > index + prefixCount else { index += prefixCount; continue }
            var end = idEnd
            let opener = index > 0 ? scalars[index - 1] : nil
            if !codeLabels.contains(where: { scalars[idEnd...].starts(with: $0.unicodeScalars) }) {
                while end < count, !endsLink(scalars[end], openedBy: opener) {
                    if (scalars[end] == "," || scalars[end] == ";"), startsLink(scalars[(end + 1)...]) { break }
                    end += 1
                }
            }
            let stop = endBeforePunctuation(scalars[idEnd..<end])
            var id = String.UnicodeScalarView(), link = String.UnicodeScalarView()
            id.append(contentsOf: scalars[(index + prefixCount)..<idEnd])
            link.append(contentsOf: scalars[index..<stop])
            var linkText = String(link)
            if linkText.utf8.count <= maximumLinkBytes {
                var takesNextLine = false
                let code = extractionCode(inLink: &linkText) ?? extractionCode(after: end, in: scalars, takesNextLine: &takesNextLine)
                let share = HandoffShareLink(link: linkText, shareID: String(id), extractionCode: code)
                result.append(Occurrence(position: index, item: .shareLink(share), takesNextLine: takesNextLine))
            }
            index = max(end, index + prefixCount)
        }
        return result
    }

    /// Only a final pwd value has a known alphabet that can separate adjoining prose without a space.
    private static func extractionCode(inLink link: inout String) -> String? {
        guard let question = link.firstIndex(of: "?") else { return nil }
        let query = link[link.index(after: question)...].split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        for part in query.split(separator: "&") {
            guard let equals = part.firstIndex(of: "="), part[..<equals].lowercased() == "pwd" else { continue }
            let value = part[part.index(after: equals)...]
            let candidate = value.prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
            guard isValidCode(String(candidate)) else { continue }
            if candidate.endIndex != value.endIndex {
                guard value.endIndex == link.endIndex, ".,;)]}".contains(value[candidate.endIndex]) else { continue }
                link.removeSubrange(candidate.endIndex...)
            }
            return String(candidate)
        }
        return nil
    }

    private static let codeLabels = ["提取码", "密码", "访问码", "提取密码"]  // l10n-ignore

    /// A code in the text after the link: the rest of the same line, or else the next line, written as `提取码：ab12`,
    /// `提取码 ab12` or `密码:ab12`.
    private static func extractionCode(after position: Int, in scalars: [Unicode.Scalar], takesNextLine: inout Bool) -> String? {
        var lineEnd = position
        while lineEnd < scalars.count, !isNewline(scalars[lineEnd]) {
            // A subsequent URL or magnet starts a new context, even if it isn't one we handle.
            if scalars[lineEnd] == ":", lineEnd + 2 < scalars.count, scalars[lineEnd + 1] == "/", scalars[lineEnd + 2] == "/" {
                // Exclude the entire scheme: its letters alone can look like an extraction code.
                var start = lineEnd
                while start > position, scalars[start - 1].isASCIILetterOrDigit || "+.-".unicodeScalars.contains(scalars[start - 1]) {
                    start -= 1
                }
                return code(in: scalars[position..<start])
            }
            if lineEnd + magnetPrefix.count <= scalars.count, matchesPrefix(scalars, at: lineEnd),
               mayStartLink(after: lineEnd > 0 ? scalars[lineEnd - 1] : nil) {
                return code(in: scalars[position..<lineEnd])
            }
            lineEnd += 1
        }
        if let code = code(in: scalars[position..<lineEnd]) { return code }
        guard lineEnd < scalars.count else { return nil }
        var nextStart = lineEnd + 1
        if scalars[lineEnd] == "\r", nextStart < scalars.count, scalars[nextStart] == "\n" { nextStart += 1 }
        var nextEnd = nextStart
        while nextEnd < scalars.count, !isNewline(scalars[nextEnd]) { nextEnd += 1 }
        var next = String.UnicodeScalarView()
        next.append(contentsOf: scalars[nextStart..<nextEnd])
        guard isExtractionCodeLine(String(next)) else { return nil }
        takesNextLine = true
        return code(in: scalars[nextStart..<nextEnd])
    }

    /// Whether `line` is an extraction-code label followed by a code and nothing else (`提取码：ab12`): the line a share link's code is
    /// written on. Such a line is never an address, a path or a playlist entry.
    static func isExtractionCodeLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for label in codeLabels where trimmed.hasPrefix(label) {
            var rest = Substring(trimmed.dropFirst(label.count))
            while let first = rest.first, first == " " || first == "\t" || first == "：" || first == ":" || first == "　" { rest = rest.dropFirst() }  // l10n-ignore
            let candidate = rest.prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
            // Nothing but the code on the line: `密码 1080p.mkv` and `密码1234.mp4` are file names, not a code line.
            if isValidCode(String(candidate)), rest.dropFirst(candidate.count).allSatisfy({ $0.isWhitespace }) { return true }
        }
        return false
    }

    private static func isNewline(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    private static func code(in line: ArraySlice<Unicode.Scalar>) -> String? {
        var text = String.UnicodeScalarView()
        text.append(contentsOf: line)
        let string = String(text)
        for label in codeLabels {
            guard let range = string.range(of: label) else { continue }
            var rest = Substring(string[range.upperBound...])
            while let first = rest.first, first == " " || first == "\t" || first == "：" || first == ":" || first == "　" { rest = rest.dropFirst() }  // l10n-ignore
            let candidate = rest.prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
            if isValidCode(String(candidate)), rest.dropFirst(candidate.count).first.map({ !($0.isASCII && ($0.isLetter || $0.isNumber)) }) ?? true {
                return String(candidate)
            }
        }
        return nil
    }

    private static func isValidCode(_ text: String) -> Bool {
        (4...8).contains(text.utf8.count) && text.utf8.allSatisfy(\.isASCIILetterOrDigit)
    }

    // MARK: flayer:// links

    /// The decoded `url` value of a `flayer://open?url=…` link (exactly one `url` item, at most 16 KiB), nil for any other link.
    static func flayerLinkValue(_ link: URL) -> String? {
        guard link.scheme?.lowercased() == "flayer", link.host?.lowercased() == "open",
              let components = URLComponents(url: link, resolvingAgainstBaseURL: false),
              let values = components.queryItems?.filter({ $0.name == "url" }), values.count == 1,
              let value = values.first?.value, value.utf8.count <= 16384 else { return nil }
        return value
    }

    /// The magnet link a `flayer://open?url=<magnet link>` link carries, nil for any other link. The link's target is taken
    /// as `FlayerURLRouter` takes it (exactly one `url` item, at most 16 KiB) but is not checked against the router's scheme list.
    static func magnet(inFlayerLink link: URL) -> HandoffMagnet? {
        guard let value = flayerLinkValue(link) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:") else { return nil }
        // The value must be one link: white space or a control character inside it means text after the link.
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.properties.generalCategory == .control }) else { return nil }
        return parseMagnet(trimmed)
    }

    // MARK: Files

    /// True when `prefix` (the first bytes of a file) starts like a bencoded dictionary: `d`, a decimal length, `:`.
    static func looksLikeBencodedDictionary(_ prefix: Data) -> Bool {
        let bytes = Array(prefix.prefix(sniffLength))
        guard bytes.first == UInt8(ascii: "d") else { return false }
        var index = 1, digits = 0
        while index < bytes.count, bytes[index].isASCIINumber { index += 1; digits += 1 }
        guard digits > 0, digits <= 7, index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return false }
        // A length has no leading zero unless it is zero itself.
        if digits > 1, bytes[1] == UInt8(ascii: "0") { return false }
        return true
    }

    /// A `.torrent` file: the extension in any letter case and a bencoded dictionary at the start. Reads at most `sniffLength` bytes.
    /// `read` returns up to the given number of bytes from the start of a file; tests replace it to see how much is asked for.
    static func isTorrentFile(_ url: URL, reading read: (URL, Int) -> Data? = { readPrefix(of: $0, count: $1) }) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() == "torrent" else { return false }
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true,
              let data = read(resolved, sniffLength) else { return false }
        return looksLikeBencodedDictionary(data)
    }

    /// The first `count` bytes of the file at `url`, nothing more is read.
    static func readPrefix(of url: URL, count: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: count)
    }

    /// The item for a file, nil when it is not a torrent file.
    static func item(forFile url: URL) -> HandoffItem? {
        isTorrentFile(url) ? .torrentFile(url) : nil
    }
}

private extension UInt8 {
    var isASCIINumber: Bool { self >= 0x30 && self <= 0x39 }
    var isASCIIHex: Bool { isASCIINumber || (self >= 0x41 && self <= 0x46) || (self >= 0x61 && self <= 0x66) }
    var isASCIILetterOrDigit: Bool { isASCIINumber || (self >= 0x41 && self <= 0x5A) || (self >= 0x61 && self <= 0x7A) }
}

private extension Character {
    var isASCIINumber: Bool { isASCII && isNumber }
}

private extension Unicode.Scalar {
    var isASCIILetterOrDigit: Bool { value < 0x80 && UInt8(value).isASCIILetterOrDigit }
}
