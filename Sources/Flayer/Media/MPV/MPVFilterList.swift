import Foundation

/// One entry of an mpv filter list (`af` / `vf`): `[@label:][!]name[=value]`.
struct MPVFilterEntry: Equatable, Sendable {
    var label: String?
    var enabled: Bool
    var name: String
    /// The text after `=` with one level of mpv quoting removed (`[...]` or `%N%...`); nil when there is no `=`.
    var value: String?
}

/// Reads the textual form of an mpv filter list, the same syntax the application writes: entries separated by
/// commas, an optional `@label:` and `!` before the name, and a value that may be quoted as `[...]` (nesting
/// allowed) or with a byte-length prefix `%N%`. Anything else that cannot be read with certainty (quotes,
/// escapes, an unterminated bracket, a length beyond the text) returns nil, so a caller that verifies a write
/// treats it as "not proven" rather than guessing.
enum MPVFilterList {
    static func parse(_ text: String) -> [MPVFilterEntry]? {
        let bytes = Array(text.utf8)
        if bytes.isEmpty { return [] }
        var index = 0
        var entries: [MPVFilterEntry] = []
        while true {
            guard let entry = entry(bytes, &index) else { return nil }
            entries.append(entry)
            if index >= bytes.count { return entries }
            guard bytes[index] == UInt8(ascii: ",") else { return nil }
            index += 1
            if index >= bytes.count { return nil }
        }
    }

    private static func entry(_ b: [UInt8], _ i: inout Int) -> MPVFilterEntry? {
        var label: String?
        if i < b.count, b[i] == UInt8(ascii: "@") {
            guard let colon = b[i...].firstIndex(of: UInt8(ascii: ":")) else { return nil }
            label = String(decoding: b[(i + 1)..<colon], as: UTF8.self)
            guard let label, !label.isEmpty, !label.contains(",") else { return nil }
            i = colon + 1
        }
        var enabled = true
        if i < b.count, b[i] == UInt8(ascii: "!") { enabled = false; i += 1 }
        let nameStart = i
        while i < b.count, b[i] != UInt8(ascii: "="), b[i] != UInt8(ascii: ",") { i += 1 }
        let name = String(decoding: b[nameStart..<i], as: UTF8.self)
        guard !name.isEmpty, !name.contains("[") , !name.contains("%"), !name.contains("\"") else { return nil }
        var value: String?
        if i < b.count, b[i] == UInt8(ascii: "=") {
            i += 1
            guard let read = readValue(b, &i) else { return nil }
            value = read
        }
        return MPVFilterEntry(label: label, enabled: enabled, name: name, value: value)
    }

    /// A value runs to the next top-level comma. When it is exactly one quoted unit, the quoting is removed.
    private static func readValue(_ b: [UInt8], _ i: inout Int) -> String? {
        guard i < b.count else { return "" }
        if b[i] == UInt8(ascii: "%") {
            var j = i + 1, length = 0
            guard j < b.count, b[j].isDigitByte else { return nil }
            while j < b.count, b[j].isDigitByte { length = length * 10 + Int(b[j] - 48); j += 1; if length > b.count { return nil } }
            guard j < b.count, b[j] == UInt8(ascii: "%"), j + 1 + length <= b.count else { return nil }
            let start = j + 1, end = start + length
            guard end == b.count || b[end] == UInt8(ascii: ",") else { return nil }
            i = end
            return String(decoding: b[start..<end], as: UTF8.self)
        }
        if b[i] == UInt8(ascii: "[") {
            var depth = 0, j = i
            while j < b.count {
                if b[j] == UInt8(ascii: "[") { depth += 1 }
                if b[j] == UInt8(ascii: "]") { depth -= 1; if depth == 0 { break } }
                j += 1
            }
            guard j < b.count, depth == 0 else { return nil }
            guard j + 1 == b.count || b[j + 1] == UInt8(ascii: ",") else { return nil }
            let inner = String(decoding: b[(i + 1)..<j], as: UTF8.self)
            i = j + 1
            return inner
        }
        let start = i
        while i < b.count, b[i] != UInt8(ascii: ",") {
            if b[i] == UInt8(ascii: "[") || b[i] == UInt8(ascii: "%") || b[i] == UInt8(ascii: "\"") { return nil }
            i += 1
        }
        return String(decoding: b[start..<i], as: UTF8.self)
    }

    /// Whether mpv's own reading of a filter property (`af` or `vf`, a JSON array of
    /// `{name, label, enabled, params}`) is what `wanted` describes.
    static func matches(wanted: String, actual items: [MPVPropertyValue]) -> Bool {
        guard let entries = parse(wanted), entries.count == items.count else { return false }
        for (entry, item) in zip(entries, items) {
            guard item["name"].text == entry.name else { return false }
            let label = item["label"].text.flatMap { $0.isEmpty ? nil : $0 }
            guard label == entry.label else { return false }
            guard (item["enabled"].bool ?? true) == entry.enabled else { return false }
            if entry.name == "lavfi" {
                guard let graph = entry.value, item["params"]["graph"].text == graph else { return false }
            } else if entry.value != nil { return false }
        }
        return true
    }
}

private extension UInt8 { var isDigitByte: Bool { self >= 48 && self <= 57 } }
