import Foundation

/// Display-text sanitiser for untrusted file, folder, drive and media names shown in menus,
/// the menu-bar item, tiles, rows, detail pages and accessibility text (priv:N2).
enum FlayerDisplayText {
    /// Localized placeholder used when a displayed name has no visible text left after sanitisation.
    static var untitledPlaceholder: String { FL("未命名") }

    /// Removes Unicode bidirectional override, embedding and isolate scalars (U+202A–U+202E, U+2066–U+2069)
    /// and C0/C1/DEL control characters, turning line breaks and tabs into single spaces.
    /// Keeps directional marks (U+200E, U+200F, U+061C), ZWJ (U+200D) and ZWNJ (U+200C) needed by
    /// real Arabic, Hebrew, Indic and emoji names.
    static func sanitized(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Line breaks, tabs and Unicode line/paragraph separators become a single space.
            if v == 0x09 || v == 0x0A || v == 0x0B || v == 0x0C || v == 0x0D || v == 0x85 || v == 0x2028 || v == 0x2029 {
                out.append(" ")
                continue
            }
            // Strip C0, DEL and C1 control characters.
            if v <= 0x1F || (v >= 0x7F && v <= 0x9F) {
                continue
            }
            // Strip bidirectional embedding/override (LRE..RLO) and isolate (LRI..PDI) controls only.
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            out.append(scalar)
        }
        return String(out)
    }

    /// Sanitises a displayed name and substitutes the localised placeholder ("未命名") when no visible characters remain.
    static func displayName(_ text: String) -> String {
        let cleaned = sanitized(text)
        let hasVisible = cleaned.unicodeScalars.contains { scalar in
            !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint
        }
        return hasVisible ? cleaned : untitledPlaceholder
    }
}
