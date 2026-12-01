import Foundation
import UniformTypeIdentifiers

/// Sizes, dates and kind names of a file as the properties panel and the inspector show them. They follow the application's own
/// language setting (界面语言), not the system locale: a Chinese interface on an English system shows 字节 and 年月日, not "Zero KB".
enum FlayerFileFacts {
    /// The locale of the interface language (FlayerL10n.locale).
    static var locale: Locale { FlayerL10n.locale }

    static func locale(for language: FlayerL10n.Language, system: Locale) -> Locale { FlayerL10n.locale(for: language, system: system) }

    static func size(_ bytes: Int64) -> String {
        bytes.formatted(ByteCountFormatStyle(style: .file, allowedUnits: .all, spellsOutZero: false, includesActualByteCount: false, locale: locale))
    }

    /// Binary byte count (1024-based: 8 GiB formats as "8 GB" / "8 Go" / "8 ГБ") in the interface language's locale.
    /// Used where capacities and usage share power-of-two limits (network video cache) so used, cap, picker and alerts agree.
    static func memorySize(_ bytes: Int64) -> String {
        bytes.formatted(ByteCountFormatStyle(style: .memory, allowedUnits: .all, spellsOutZero: false, includesActualByteCount: false, locale: locale))
    }

    static func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }

    /// The time of day ("14:30", "2:30 PM") in the language in use.
    static func clock(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
    }

    /// A transfer speed ("1,2 MB/s").
    static func speed(_ bytesPerSecond: Double) -> String { size(Int64(bytesPerSecond)) + "/s" }

    /// The kind of a file: its extension in capitals and one word of the interface language for the family (MKV 视频, MP3 Audio).
    /// The system's own kind names ("MKV File") follow the system locale and cannot be asked for another language, so they are not used.
    static func kind(extension ext: String, type: UTType?) -> String? {
        let name = ext.uppercased()
        guard !name.isEmpty else { return nil }
        let family: String
        if let type, type.conforms(to: .audio) { family = FL("音频") }
        else if let type, type.conforms(to: .movie) || type.conforms(to: .video) { family = FL("视频") }
        else { family = FL("文件") }
        return name + " " + family
    }
}
