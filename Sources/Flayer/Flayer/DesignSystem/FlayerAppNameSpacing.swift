import Foundation

/// Adjusts spacing around an inserted application name in Chinese (both scripts) and Japanese sentences:
/// no ASCII space stands between the name and a neighbouring Han or kana character, while Latin names keep
/// their spaces and all other languages remain unchanged.
enum FlayerAppNameSpacing {
    static func format(_ sentence: String, appName: String, language: FlayerL10n.Language = FlayerL10n.current) -> String {
        guard language == .zhHans || language == .zhHant || language == .ja, !appName.isEmpty else {
            return sentence
        }
        let leadingCJK = firstVisibleScalar(in: appName).map(isHanOrKana) ?? false
        let trailingCJK = lastVisibleScalar(in: appName).map(isHanOrKana) ?? false
        guard leadingCJK || trailingCJK else { return sentence }

        var output = ""
        output.reserveCapacity(sentence.count)
        var cursor = sentence.startIndex
        while let range = sentence.range(of: appName, range: cursor..<sentence.endIndex) {
            var prefixEnd = range.lowerBound
            if leadingCJK,
               prefixEnd > cursor,
               let spaceIndex = sentence.index(prefixEnd, offsetBy: -1, limitedBy: cursor),
               sentence[spaceIndex] == " ",
               let beforeIndex = sentence.index(spaceIndex, offsetBy: -1, limitedBy: sentence.startIndex),
               lastVisibleScalar(in: sentence[beforeIndex]).map(isHanOrKana) == true {
                prefixEnd = spaceIndex
            }
            output.append(contentsOf: sentence[cursor..<prefixEnd])
            output.append(contentsOf: sentence[range])

            var nextCursor = range.upperBound
            if trailingCJK,
               nextCursor < sentence.endIndex,
               sentence[nextCursor] == " " {
                let afterIndex = sentence.index(after: nextCursor)
                if afterIndex < sentence.endIndex,
                   firstVisibleScalar(in: sentence[afterIndex]).map(isHanOrKana) == true {
                    nextCursor = afterIndex
                }
            }
            cursor = nextCursor
        }
        output.append(contentsOf: sentence[cursor..<sentence.endIndex])
        return output
    }

    private static func firstVisibleScalar(in string: String) -> Unicode.Scalar? {
        string.unicodeScalars.first { $0 != "\u{2060}" }
    }

    private static func lastVisibleScalar(in string: String) -> Unicode.Scalar? {
        string.unicodeScalars.last { $0 != "\u{2060}" }
    }

    private static func firstVisibleScalar(in character: Character) -> Unicode.Scalar? {
        character.unicodeScalars.first { $0 != "\u{2060}" }
    }

    private static func lastVisibleScalar(in character: Character) -> Unicode.Scalar? {
        character.unicodeScalars.last { $0 != "\u{2060}" }
    }

    static func isHanOrKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,       // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,       // CJK Unified Ideographs
             0xF900...0xFAFF,       // CJK Compatibility Ideographs
             0x20000...0x323AF,     // CJK Unified Ideographs Extensions B–I
             0x2F800...0x2FA1F,     // CJK Compatibility Ideographs Supplement
             0x3005, 0x3007,        // 々, 〇
             0x3041...0x3096,       // Hiragana
             0x3099...0x309F,       // Hiragana combining & iteration marks
             0x30A1...0x30FA,       // Katakana
             0x30FC...0x30FF,       // Prolonged sound mark ー & Katakana iteration marks
             0x31F0...0x31FF,       // Katakana Phonetic Extensions
             0xFF66...0xFF9F,       // Halfwidth Katakana
             0x1B000...0x1B16F:     // Kana Supplement / Extended-A / Small Kana Extension
            return true
        default:
            return false
        }
    }
}
