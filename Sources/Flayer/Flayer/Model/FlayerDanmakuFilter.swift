import Foundation

/// 弹幕屏蔽: plain words block comments containing them (case-insensitive) and may share a
/// line, separated by commas; a line written as /pattern/ is one regular expression, whose
/// commas belong to the pattern.
struct FlayerDanmakuFilter: Equatable {
    let source: String
    private let words: [String]
    private let patterns: [NSRegularExpression]
    /// Entries that are not valid regular expressions (shown in settings).
    let invalidPatterns: [String]

    init(_ source: String) {
        self.source = source
        var words: [String] = [], patterns: [NSRegularExpression] = [], invalid: [String] = []
        for raw in source.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.count > 2, line.hasPrefix("/"), line.hasSuffix("/") {
                let body = String(line.dropFirst().dropLast())
                if let regex = try? NSRegularExpression(pattern: body, options: [.caseInsensitive]) { patterns.append(regex) }
                else { invalid.append(line) }
                continue
            }
            for word in line.split(whereSeparator: { $0 == "," || $0 == "，" }) {  // l10n-ignore
                let entry = word.trimmingCharacters(in: .whitespaces)
                if !entry.isEmpty { words.append(entry.lowercased()) }
            }
        }
        self.words = words; self.patterns = patterns; self.invalidPatterns = invalid
    }

    var isEmpty: Bool { words.isEmpty && patterns.isEmpty }

    func allows(_ text: String) -> Bool {
        guard !isEmpty else { return true }
        let lower = text.lowercased()
        if words.contains(where: { lower.contains($0) }) { return false }
        let range = NSRange(text.startIndex..., in: text)
        return !patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }
}
