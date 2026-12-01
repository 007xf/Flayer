import Foundation
import os

/// The language of the invented sample data of `Flayer --render-ui` (file names, titles, overviews, cast, chapters, folders, device
/// names). The interface language is a separate setting (`--language`): it comes from the language tables and does not reach the sample
/// data, which is written in Simplified Chinese. `--sample-text latin` swaps every such string for an invented English counterpart of the
/// same kind and about the same length, so that pictures for an English page do not show Chinese file names or cast lists.
///
/// Both texts sit side by side at each use: `FlayerRenderSampleText.pick("夜班医生", latin: "Night Ward")`. In the default mode `pick`
/// returns the first text, so nothing changes for a run without the option.
enum FlayerRenderSampleText {
    enum Mode: String, CaseIterable {
        case `default`, latin
    }

    /// Process-wide, set once at the start of a render run (before the surface list or any fixture is built, because some surfaces keep
    /// texts they read while the list is made) and put back when the run ends. A lock keeps the read valid from any thread.
    private static let storage = OSAllocatedUnfairLock(initialState: Mode.default)

    static var mode: Mode {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }

    /// `source` in the default mode, `latin` in the latin mode.
    static func pick<Value>(_ source: Value, latin: Value) -> Value {
        mode == .latin ? latin : source
    }

    /// Runs `body` with `mode`, and puts the previous mode back afterwards.
    static func scoped<Result>(_ newMode: Mode, _ body: () throws -> Result) rethrows -> Result {
        let previous = mode
        mode = newMode
        defer { mode = previous }
        return try body()
    }

    /// Whether `text` holds only Latin script, digits, symbols the sample texts use and punctuation (no CJK, kana, Hangul, Cyrillic,
    /// Arabic and so on). The latin mode promises this for every sample string.
    static func isLatinOnly(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0...0x024F: return true          // ASCII, Latin-1 Supplement (including · and ×), Latin Extended-A and -B
            case 0x2000...0x206F: return true     // General Punctuation (en and em dash, ellipsis, curly quotes)
            case 0x20A0...0x20CF: return true     // Currency Symbols
            default: return false
            }
        }
    }
}
