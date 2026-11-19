import Foundation

// MARK: - Format

/// Subtitle formats of the classic subtitle engine (SRT/ASS/SSA/VTT/
/// SAMI/MicroDVD/MPL2/TMP) plus YouTube timed-text XML for the web extensions.
public enum SubtitleFormat: String, CaseIterable, Codable, Sendable {
    case srt
    case ass
    case ssa
    case webVTT
    case sami
    case microDVD
    case mpl2
    case tmp
    case subViewer
    case youTubeXML
    case unknown

    public static let fileExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "webvtt", "smi", "sami", "sub", "mpl2", "tmp", "xml", "ttml"
    ]

    public init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "srt": self = .srt
        case "ass": self = .ass
        case "ssa": self = .ssa
        case "vtt", "webvtt": self = .webVTT
        case "smi", "sami": self = .sami
        case "sub": self = .microDVD
        case "mpl2": self = .mpl2
        case "tmp": self = .tmp
        case "xml", "ttml": self = .youTubeXML
        default: return nil
        }
    }

    public var fileExtension: String {
        switch self {
        case .srt: return "srt"
        case .ass: return "ass"
        case .ssa: return "ssa"
        case .webVTT: return "vtt"
        case .sami: return "smi"
        case .microDVD, .subViewer: return "sub"
        case .mpl2: return "mpl2"
        case .tmp: return "tmp"
        case .youTubeXML: return "xml"
        case .unknown: return "srt"
        }
    }

    public var displayName: String {
        switch self {
        case .srt: return "SubRip (SRT)"
        case .ass: return "Advanced SubStation Alpha (ASS)"
        case .ssa: return "SubStation Alpha (SSA)"
        case .webVTT: return "WebVTT"
        case .sami: return "SAMI (SMI)"
        case .microDVD: return "MicroDVD (SUB)"
        case .mpl2: return "MPL2"
        case .tmp: return "TMP Player"
        case .subViewer: return "SubViewer"
        case .youTubeXML: return "YouTube timed text (XML)"
        case .unknown: return "Unknown"
        }
    }

    /// Formats the exporter can serialize (ASS/SSA are exported as SRT).
    public var exportExtension: String {
        switch self {
        case .ass, .ssa: return "srt"
        default: return fileExtension
        }
    }
}

// MARK: - Color

/// A subtitle color independent of the source format (ASS uses AABBGGRR,
/// WebVTT uses CSS colors, SRT font tags use #RRGGBB / named colors).
public struct SubtitleColor: Hashable, Codable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red.clamped01
        self.green = green.clamped01
        self.blue = blue.clamped01
        self.alpha = alpha.clamped01
    }

    public static let white = SubtitleColor(red: 1, green: 1, blue: 1)
    public static let black = SubtitleColor(red: 0, green: 0, blue: 0)
    public static let clear = SubtitleColor(red: 0, green: 0, blue: 0, alpha: 0)

    /// Parses ASS/SSA colors: &HAABBGGRR, &HBBGGRR, decimal BGR values.
    public init(ass string: String) {
        var value = string.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("&H") || value.hasPrefix("&h") { value = String(value.dropFirst(2)) }
        value = value.replacingOccurrences(of: "&", with: "")
        let digits = value.filter { $0.isHexDigit }
        guard let number = UInt32(digits, radix: 16) else {
            self = .white
            return
        }
        let alphaByte: UInt32
        let bgr: UInt32
        if digits.count > 6 {
            alphaByte = (number >> 24) & 0xFF
            bgr = number & 0xFFFFFF
        } else {
            alphaByte = 0
            bgr = number & 0xFFFFFF
        }
        let blue = Double(bgr & 0xFF) / 255
        let green = Double((bgr >> 8) & 0xFF) / 255
        let red = Double((bgr >> 16) & 0xFF) / 255
        let alpha = 1 - Double(alphaByte) / 255
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// Parses #RGB, #RRGGBB or #AARRGGBB CSS hex colors.
    public init(hex string: String) {
        var value = string.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("#") { value = String(value.dropFirst()) }
        guard let number = UInt32(value, radix: 16) else {
            self = .white
            return
        }
        switch value.count {
        case 3:
            let r = Double((number >> 8) & 0xF) / 15
            let g = Double((number >> 4) & 0xF) / 15
            let b = Double(number & 0xF) / 15
            self.init(red: r, green: g, blue: b)
        case 6:
            self.init(red: Double((number >> 16) & 0xFF) / 255,
                      green: Double((number >> 8) & 0xFF) / 255,
                      blue: Double(number & 0xFF) / 255)
        case 8:
            self.init(red: Double((number >> 16) & 0xFF) / 255,
                      green: Double((number >> 8) & 0xFF) / 255,
                      blue: Double(number & 0xFF) / 255,
                      alpha: Double((number >> 24) & 0xFF) / 255)
        default:
            self = .white
        }
    }

    /// Parses CSS named colors used by WebVTT and SRT font tags.
    public init(cssNamed name: String) {
        switch name.lowercased() {
        case "white": self = .white
        case "black": self = .black
        case "red": self = SubtitleColor(red: 1, green: 0, blue: 0)
        case "lime", "green": self = SubtitleColor(red: 0, green: 1, blue: 0)
        case "blue": self = SubtitleColor(red: 0, green: 0, blue: 1)
        case "yellow": self = SubtitleColor(red: 1, green: 1, blue: 0)
        case "cyan", "aqua": self = SubtitleColor(red: 0, green: 1, blue: 1)
        case "magenta", "fuchsia": self = SubtitleColor(red: 1, green: 0, blue: 1)
        case "silver": self = SubtitleColor(red: 0.75, green: 0.75, blue: 0.75)
        case "gray", "grey": self = SubtitleColor(red: 0.5, green: 0.5, blue: 0.5)
        case "orange": self = SubtitleColor(red: 1, green: 0.65, blue: 0)
        default: self = .white
        }
    }

    public var cssHex: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }

    public var cssRGBA: String {
        String(format: "rgba(%d, %d, %d, %.2f)", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()), alpha)
    }

    /// ASS/SSA representation (&HAABBGGRR).
    public var assString: String {
        let a = Int(((1 - alpha) * 255).rounded()) & 0xFF
        let b = Int((blue * 255).rounded()) & 0xFF
        let g = Int((green * 255).rounded()) & 0xFF
        let r = Int((red * 255).rounded()) & 0xFF
        return String(format: "&H%02X%02X%02X%02X", a, b, g, r)
    }
}

// MARK: - Styles

/// One ASS/SSA style definition with all style fields.
/// SSA (v4) files use a shorter field set; absent fields keep these defaults.
public struct SubtitleStyle: Identifiable, Hashable, Codable, Sendable {
    public var name: String = "Default"
    public var fontName: String = "Arial"
    public var fontSize: Double = 20
    public var primaryColor: SubtitleColor = .white
    public var secondaryColor: SubtitleColor = .white
    public var outlineColor: SubtitleColor = .black
    public var backColor: SubtitleColor = .clear
    public var bold: Bool = false
    public var italic: Bool = false
    public var underline: Bool = false
    public var strikeOut: Bool = false
    public var scaleX: Double = 100
    public var scaleY: Double = 100
    public var spacing: Double = 0
    public var angle: Double = 0
    /// 1 = outline+shadow, 3 = opaque box (ASS BorderStyle).
    public var borderStyle: Int = 1
    public var outline: Double = 2
    public var shadow: Double = 0
    /// ASS numpad alignment (1-9).
    public var alignment: Int = 2
    public var marginLeft: Double = 10
    public var marginRight: Double = 10
    public var marginVertical: Double = 10
    public var encoding: Int = 1

    public var id: String { name }

    public init() {}

    public init(name: String, fontName: String = "Arial", fontSize: Double = 20) {
        self.name = name
        self.fontName = fontName
        self.fontSize = fontSize
    }

    public static let fallback = SubtitleStyle()
}

/// Effective rendering values resolved from the user's SubtitleSettings plus the
/// cue/ASS style. Consumed by port-ui's SwiftUI subtitle renderer.
public struct SubtitleRenderStyle: Equatable, Sendable {
    public var fontName: String = "Helvetica Neue"
    public var fontSize: Double = 42
    public var primaryColor: SubtitleColor = .white
    public var outlineColor: SubtitleColor = .black
    public var backgroundColor: SubtitleColor = .clear
    public var outlineWidth: Double = 2
    public var shadow: Bool = true
    public var shadowOffset: Double = 2
    public var bold: Bool = false
    public var italic: Bool = false
    public var underline: Bool = false
    /// ASS numpad alignment (1-9): 1-3 bottom, 4-6 middle, 7-9 top.
    public var alignment: Int = 2
    public var marginLeft: Double = 40
    public var marginRight: Double = 40
    public var marginBottom: Double = 40
    public var opacity: Double = 1
    public var lineSpacing: Double = 1.2
    public var strokeOnly: Bool = false
    public var playResX: Double = 0
    public var playResY: Double = 0
    public var isASS: Bool = false

    public init() {}

    public var horizontalAlignment: Int {
        switch alignment {
        case 1, 4, 7: return 0
        case 2, 5, 8: return 1
        case 3, 6, 9: return 2
        default: return 1
        }
    }

    public var verticalAlignment: Int {
        switch alignment {
        case 7, 8, 9: return 2
        case 4, 5, 6: return 1
        default: return 0
        }
    }
}

// MARK: - Cue

/// An explicit on-screen position parsed from ASS \pos / \move or VTT cue settings.
public struct SubtitlePosition: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    /// True when x/y are percentages of the video rect instead of script pixels.
    public var isRelative: Bool

    public init(x: Double, y: Double, isRelative: Bool = false) {
        self.x = x
        self.y = y
        self.isRelative = isRelative
    }
}

/// One timed subtitle line.
public struct SubtitleCue: Identifiable, Hashable, Codable, Sendable {
    public var id: Int
    public var start: Double
    public var end: Double
    public var text: String
    public var rawText: String
    public var styleName: String
    public var actor: String
    public var layer: Int
    public var position: SubtitlePosition?
    public var alignment: Int
    public var marginLeft: Double
    public var marginRight: Double
    public var marginVertical: Double
    public var isComment: Bool
    public var isKaraoke: Bool
    public var isDrawing: Bool
    public var confidence: Double

    public init(id: Int = 0,
                start: Double,
                end: Double,
                text: String,
                rawText: String? = nil,
                styleName: String = "",
                actor: String = "",
                layer: Int = 0,
                position: SubtitlePosition? = nil,
                alignment: Int = 0,
                marginLeft: Double = 0,
                marginRight: Double = 0,
                marginVertical: Double = 0,
                isComment: Bool = false,
                isKaraoke: Bool = false,
                isDrawing: Bool = false,
                confidence: Double = 1) {
        self.id = id
        self.start = start
        self.end = max(end, start)
        self.text = text
        self.rawText = rawText ?? text
        self.styleName = styleName
        self.actor = actor
        self.layer = layer
        self.position = position
        self.alignment = alignment
        self.marginLeft = marginLeft
        self.marginRight = marginRight
        self.marginVertical = marginVertical
        self.isComment = isComment
        self.isKaraoke = isKaraoke
        self.isDrawing = isDrawing
        self.confidence = confidence
    }

    public var duration: Double { max(0, end - start) }

    public func contains(_ time: Double) -> Bool {
        time >= start && time < end
    }
}

// MARK: - Document

/// A fully parsed subtitle file.
public struct SubtitleDocument: Sendable {
    public var format: SubtitleFormat
    public var cues: [SubtitleCue]
    public var styles: [SubtitleStyle]
    public var scriptInfo: [String: String]
    public var playResX: Double
    public var playResY: Double
    public var title: String
    public var warnings: [String]
    public var encodingName: String

    public init(format: SubtitleFormat = .unknown,
                cues: [SubtitleCue] = [],
                styles: [SubtitleStyle] = [],
                scriptInfo: [String: String] = [:],
                playResX: Double = 0,
                playResY: Double = 0,
                title: String = "",
                warnings: [String] = [],
                encodingName: String = "") {
        self.format = format
        self.cues = cues
        self.styles = styles
        self.scriptInfo = scriptInfo
        self.playResX = playResX
        self.playResY = playResY
        self.title = title
        self.warnings = warnings
        self.encodingName = encodingName
    }

    public var sortedCues: [SubtitleCue] {
        cues.enumerated().sorted { lhs, rhs in
            if lhs.element.start == rhs.element.start { return lhs.offset < rhs.offset }
            return lhs.element.start < rhs.element.start
        }.map(\.element)
    }

    public var duration: Double {
        cues.map(\.end).max() ?? 0
    }

    public func style(named name: String) -> SubtitleStyle? {
        styles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
}

// MARK: - Utils

extension Double {
    var clamped01: Double { Swift.min(1, Swift.max(0, self)) }
}
