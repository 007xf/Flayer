import Foundation

/// Optional layout/context controls. The original lexical preservation behavior
/// remains the default for existing callers; the Flayer job controller opts in.
public struct SubtitleTranslationOptions: Sendable {
    public enum TranslatedPosition: String, Codable, Sendable { case below, above }
    public var translateWholeCue: Bool
    public var translatedPosition: TranslatedPosition
    public var translatedScale: Double
    public var translatedColorRGBA: UInt32?
    public var translatedFontName: String?
    public init(translateWholeCue: Bool = false, translatedPosition: TranslatedPosition = .below,
                translatedScale: Double = 1, translatedColorRGBA: UInt32? = nil,
                translatedFontName: String? = nil) {
        self.translateWholeCue = translateWholeCue
        self.translatedPosition = translatedPosition
        self.translatedScale = translatedScale
        self.translatedColorRGBA = translatedColorRGBA
        self.translatedFontName = translatedFontName
    }

    func assLayoutTags() throws -> String {
        guard translatedScale.isFinite, (0.25...2).contains(translatedScale) else {
            throw SubtitleTranslationError.invalidTranslation
        }
        var tags = ""
        if translatedScale != 1 {
            let scale = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), translatedScale * 100)
            tags += "\\fscx\(scale)\\fscy\(scale)"
        }
        if let rgba = translatedColorRGBA {
            let red = (rgba >> 24) & 255, green = (rgba >> 16) & 255, blue = (rgba >> 8) & 255
            tags += String(format: "\\1c&H%02X%02X%02X&\\1a&H%02X&", blue, green, red, 255 - (rgba & 255))
        }
        if let font = translatedFontName {
            guard !font.isEmpty, font.count <= 128, !font.contains(where: { "{}\\\r\n\0".contains($0) }),
                  !font.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw SubtitleTranslationError.invalidTranslation
            }
            tags += "\\fn" + font
        }
        return tags.isEmpty ? "" : "{" + tags + "}"
    }
}

public struct SubtitleGlossaryEntry: Codable, Equatable, Sendable {
    public let source: String
    public let target: String
    public init(source: String, target: String) { self.source = source; self.target = target }
}
