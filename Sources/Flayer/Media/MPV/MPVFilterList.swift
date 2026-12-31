import Foundation

/// One entry of an mpv filter list (`af` / `vf`): `[@label:][!]name[=value]`.
struct MPVFilterEntry: Equatable, Sendable {
    var label: String?
    var enabled: Bool
    var name: String
    /// The text after `=` with one level of mpv quoting removed (`[...]` or `%N%...`); nil when there is no `=`.
    var value: String?
    var named: [String: String]? = nil
}

/// Reads the textual form of an mpv filter list, the same syntax the application writes: entries separated by
/// commas, an optional `@label:` and `!` before the name, and a value that may be quoted as `[...]` (nesting
/// allowed) or with a byte-length prefix `%N%`. Anything else that cannot be read with certainty (quotes,
/// escapes, an unterminated bracket, a length beyond the text) returns nil, so a caller that verifies a write
/// treats it as "not proven" rather than guessing.
enum MPVFilterList {
    static func parse(_ text: String, nativeParameters: Bool = true) -> [MPVFilterEntry]? {
        let bytes = Array(text.utf8)
        if bytes.isEmpty { return [] }
        var index = 0
        var entries: [MPVFilterEntry] = []
        while true {
            guard let entry = entry(bytes, &index, nativeParameters: nativeParameters) else { return nil }
            entries.append(entry)
            if index >= bytes.count { return entries }
            guard bytes[index] == UInt8(ascii: ",") else { return nil }
            index += 1
            if index >= bytes.count { return nil }
        }
    }

    private static func entry(_ b: [UInt8], _ i: inout Int, nativeParameters: Bool) -> MPVFilterEntry? {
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
            if nativeParameters && name != "lavfi" {
                guard b[nameStart..<(i - 1)].allSatisfy(\.isIdentifierByte) else { return nil }
                var pairs: [String: String] = [:]
                repeat {
                    let keyStart = i
                    while i < b.count, b[i].isIdentifierByte { i += 1 }
                    guard i > keyStart, i < b.count, b[i] == UInt8(ascii: "=") else { return nil }
                    let key = String(decoding: b[keyStart..<i], as: UTF8.self); i += 1
                    guard pairs[key] == nil, let part = readValue(b, &i, named: true) else { return nil }
                    pairs[key] = part
                    if i == b.count || b[i] == UInt8(ascii: ",") { break }
                    guard b[i] == UInt8(ascii: ":") else { return nil }; i += 1
                } while true
                return .init(label: label, enabled: enabled, name: name, value: nil, named: pairs)
            }
            guard let read = readValue(b, &i) else { return nil }
            value = read
        }
        return MPVFilterEntry(label: label, enabled: enabled, name: name, value: value)
    }

    /// A value runs to the next top-level comma. When it is exactly one quoted unit, the quoting is removed.
    private static func readValue(_ b: [UInt8], _ i: inout Int, named: Bool = false) -> String? {
        func boundary(_ j: Int) -> Bool { j == b.count || b[j] == UInt8(ascii: ",") || (named && b[j] == UInt8(ascii: ":")) }
        guard i < b.count else { return "" }
        // mpv 0.41 read_subparam/split_subconf: quotes are not shell escapes; lengths count bytes.
        if named && b[i] == UInt8(ascii: "\"") {
            guard let end = b[(i + 1)...].firstIndex(of: b[i]), boundary(end + 1) else { return nil }
            defer { i = end + 1 }; return String(decoding: b[(i + 1)..<end], as: UTF8.self)
        }
        if b[i] == UInt8(ascii: "%") {
            var j = i + 1, length = 0
            // Upstream reads base 0; accept the emitter's canonical decimal, not ambiguous octal.
            if named && j + 1 < b.count && b[j] == 48 && b[j + 1].isDigitByte { return nil }
            guard j < b.count, b[j].isDigitByte else { return nil }
            while j < b.count, b[j].isDigitByte { length = length * 10 + Int(b[j] - 48); j += 1; if length > b.count { return nil } }
            guard j < b.count, b[j] == UInt8(ascii: "%"), j + 1 + length <= b.count else { return nil }
            let start = j + 1, end = start + length
            guard boundary(end) else { return nil }
            i = end
            return named ? String(bytes: b[start..<end], encoding: .utf8) : String(decoding: b[start..<end], as: UTF8.self)
        }
        if b[i] == UInt8(ascii: "[") {
            var depth = 0, j = i
            while j < b.count {
                if b[j] == UInt8(ascii: "[") { depth += 1 }
                if b[j] == UInt8(ascii: "]") { depth -= 1; if depth == 0 { break } }
                j += 1
            }
            guard j < b.count, depth == 0 else { return nil }
            guard boundary(j + 1) else { return nil }
            let inner = String(decoding: b[(i + 1)..<j], as: UTF8.self)
            i = j + 1
            return inner
        }
        let start = i
        while !boundary(i) {
            if named && [UInt8(ascii: "\\"), UInt8(ascii: "="), UInt8(ascii: "]"), UInt8(ascii: "'")].contains(b[i]) { return nil }
            if b[i] == UInt8(ascii: "[") || b[i] == UInt8(ascii: "%") || b[i] == UInt8(ascii: "\"") { return nil }
            i += 1
        }
        return String(decoding: b[start..<i], as: UTF8.self)
    }

    /// Whether mpv's own reading of a filter property (`af` or `vf`, a JSON array of
    /// `{name, label, enabled, params}`) is what `wanted` describes.
    static func matches(wanted: String, actual items: [MPVPropertyValue], nativeParameters: Bool = true) -> Bool {
        guard let entries = parse(wanted, nativeParameters: nativeParameters), entries.count == items.count else { return false }
        for (entry, item) in zip(entries, items) {
            guard item["name"].text == entry.name else { return false }
            let label = item["label"].text.flatMap { $0.isEmpty ? nil : $0 }
            guard label == entry.label else { return false }
            guard (item["enabled"].bool ?? true) == entry.enabled else { return false }
            if entry.name == "lavfi" {
                guard let graph = entry.value, item["params"]["graph"].text == graph else { return false }
            } else if let named = entry.named {
                guard case .object(let actual) = item["params"], actual.count == named.count,
                      named.allSatisfy({ key, value in actual[key]?.text?.utf8.elementsEqual(value.utf8) == true }) else { return false }
            } else if entry.value != nil { return false }
            else if nativeParameters, item["params"] != .null, item["params"] != .object([:]) { return false }
        }
        return true
    }
}

private extension UInt8 {
    var isDigitByte: Bool { self >= 48 && self <= 57 }
    var isIdentifierByte: Bool { isDigitByte || (65...90).contains(self) || (97...122).contains(self) || self == 45 || self == 95 }
}
