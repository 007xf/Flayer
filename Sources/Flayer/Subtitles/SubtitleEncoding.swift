import Foundation

/// Robust subtitle/script text decoding modelled on the classic "subtitle
/// encoding" options: UTF-8(BOM), UTF-16 LE/BE(BOM or heuristic), CP949/EUC-KR,
/// GB18030/GBK, Big5, Shift-JIS, EUC-JP and the Windows codepages, with
/// NSString's statistical encoding detection as the primary fallback.
public enum SubtitleTextDecoder {
    public struct DecodedText: Sendable {
        public var text: String
        public var encoding: String.Encoding
        public var encodingName: String
        public var hadBOM: Bool
        public var usedLossyConversion: Bool

        public init(text: String, encoding: String.Encoding, encodingName: String, hadBOM: Bool, usedLossyConversion: Bool = false) {
            self.text = text
            self.encoding = encoding
            self.encodingName = encodingName
            self.hadBOM = hadBOM
            self.usedLossyConversion = usedLossyConversion
        }
    }

    // MARK: Public API

    public static func decode(url: URL, preference: String = "auto") throws -> DecodedText {
        let data = try Data(contentsOf: url)
        return decode(data: data, preference: preference)
    }

    public static func decode(data: Data, preference: String = "auto") -> DecodedText {
        // 1. Byte order marks always win.
        if let bom = decodeBOM(data) { return bom }

        // 2. Explicit user encoding preference.
        let preference = preference.trimmingCharacters(in: .whitespaces).lowercased()
        if !preference.isEmpty, preference != "auto", preference != "default" {
            if let encoding = ClassicText.textEncoding(named: preference),
               let text = String(data: data, encoding: encoding) {
                return DecodedText(text: normalized(text), encoding: encoding,
                                   encodingName: ClassicText.encodingDisplayName(encoding), hadBOM: false)
            }
        }

        // 3. BOM-less UTF-16 heuristic (video-subtitle exports are often UTF-16LE).
        if let heuristic = decodeBOMlessUTF16(data) { return heuristic }

        // 4. Strict UTF-8.
        if let text = String(data: data, encoding: .utf8) {
            return DecodedText(text: normalized(text), encoding: .utf8, encodingName: "utf-8", hadBOM: false)
        }

        // 5. NSString statistical detection with the classic subtitle encodings.
        let suggested = suggestedEncodings()
        var converted: NSString?
        var lossy = ObjCBool(false)
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: suggested.map(\.rawValue),
            .useOnlySuggestedEncodingsKey: false
        ]
        let detected = NSString.stringEncoding(for: data,
                                               encodingOptions: options,
                                               convertedString: &converted,
                                               usedLossyConversion: &lossy)
        if detected != 0, let converted {
            let encoding = String.Encoding(rawValue: detected)
            return DecodedText(text: normalized(converted as String),
                               encoding: encoding,
                               encodingName: ClassicText.encodingDisplayName(encoding),
                               hadBOM: false,
                               usedLossyConversion: lossy.boolValue)
        }

        // 6. Ordered multi-byte fallbacks (String returns nil on invalid sequences).
        for encoding in suggested where ![.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian].contains(encoding) {
            if let text = String(data: data, encoding: encoding), !text.isEmpty, !looksLikeMojibake(text) {
                return DecodedText(text: normalized(text), encoding: encoding,
                                   encodingName: ClassicText.encodingDisplayName(encoding), hadBOM: false)
            }
        }

        // 7. Last resort: lossy UTF-8.
        return DecodedText(text: normalized(String(decoding: data, as: UTF8.self)),
                           encoding: .utf8, encodingName: "utf-8 (lossy)", hadBOM: false, usedLossyConversion: true)
    }

    /// Detects the encoding name without returning the whole text.
    public static func detectEncodingName(data: Data) -> String {
        decode(data: data).encodingName
    }

    // MARK: Encodings

    /// Encodings attempted, in classic priority order for CJK subtitles.
    public static func suggestedEncodings() -> [String.Encoding] {
        var encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian]
        let names = ["cp949", "gb18030", "big5", "shift-jis", "euc-jp", "windows-1251", "windows-1252", "macroman"]
        for name in names {
            if let encoding = ClassicText.textEncoding(named: name) { encodings.append(encoding) }
        }
        return encodings
    }

    private static func suggestedEncodingsList() -> [String.Encoding] { suggestedEncodings() }

    // MARK: BOM

    private static func decodeBOM(_ data: Data) -> DecodedText? {
        let bytes = [UInt8](data.prefix(4))
        guard !bytes.isEmpty else { return nil }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            guard let text = String(data: data.dropFirst(3), encoding: .utf8) else { return nil }
            return DecodedText(text: normalized(text), encoding: .utf8, encodingName: "utf-8 (BOM)", hadBOM: true)
        }
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) {
            guard let text = String(data: data.dropFirst(4), encoding: .utf32LittleEndian) else { return nil }
            return DecodedText(text: normalized(text), encoding: .utf32LittleEndian, encodingName: "utf-32le (BOM)", hadBOM: true)
        }
        if bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            guard let text = String(data: data.dropFirst(4), encoding: .utf32BigEndian) else { return nil }
            return DecodedText(text: normalized(text), encoding: .utf32BigEndian, encodingName: "utf-32be (BOM)", hadBOM: true)
        }
        if bytes.starts(with: [0xFF, 0xFE]) {
            guard let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) else { return nil }
            return DecodedText(text: normalized(text), encoding: .utf16LittleEndian, encodingName: "utf-16le (BOM)", hadBOM: true)
        }
        if bytes.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) else { return nil }
            return DecodedText(text: normalized(text), encoding: .utf16BigEndian, encodingName: "utf-16be (BOM)", hadBOM: true)
        }
        return nil
    }

    private static func decodeBOMlessUTF16(_ data: Data) -> DecodedText? {
        guard data.count >= 4, data.count % 2 == 0 else { return nil }
        let sample = [UInt8](data.prefix(1024))
        var evenZeros = 0
        var oddZeros = 0
        var pairs = 0
        var index = 0
        while index + 1 < sample.count {
            if sample[index] == 0 { evenZeros += 1 }
            if sample[index + 1] == 0 { oddZeros += 1 }
            pairs += 1
            index += 2
        }
        guard pairs > 0 else { return nil }
        let evenRatio = Double(evenZeros) / Double(pairs)
        let oddRatio = Double(oddZeros) / Double(pairs)
        if oddRatio > 0.3 && evenRatio < 0.1 {
            // ASCII chars have the high byte zero in little endian.
            if let text = String(data: data, encoding: .utf16LittleEndian) {
                return DecodedText(text: normalized(text), encoding: .utf16LittleEndian, encodingName: "utf-16le", hadBOM: false)
            }
        }
        if evenRatio > 0.3 && oddRatio < 0.1 {
            if let text = String(data: data, encoding: .utf16BigEndian) {
                return DecodedText(text: normalized(text), encoding: .utf16BigEndian, encodingName: "utf-16be", hadBOM: false)
            }
        }
        return nil
    }

    // MARK: Heuristics

    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
    }

    /// Cheap mojibake guard for single-byte fallbacks.
    private static func looksLikeMojibake(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        let sample = text.prefix(512)
        let bad = sample.filter { character in
            guard let scalar = character.unicodeScalars.first else { return true }
            if scalar.value == 0xFFFD { return true }
            if scalar.value < 0x20 && scalar != "\n" && scalar != "\t" && scalar != "\r" { return true }
            if (0xE000...0xF8FF).contains(scalar.value) { return true }
            return false
        }
        return Double(bad.count) / Double(sample.count) > 0.2
    }
}
