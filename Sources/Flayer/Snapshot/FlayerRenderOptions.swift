import Foundation

/// Arguments of `Flayer --render-ui`, which renders interface surfaces to PNG without showing a window.
struct FlayerRenderOptions: Equatable {
    enum Appearance: String, CaseIterable { case light, dark }

    struct ParseError: Error, Equatable, CustomStringConvertible {
        let description: String
    }

    static let usage = """
    Usage: Flayer --render-ui --out <dir> [--surface <name>]... [--appearance light|dark|both] [--size WxH]
                   [--reduce-motion] [--reduce-transparency] [--increase-contrast] [--text-size small|standard|large|larger|largest]
                   [--legacy-materials] [--launch-progress 0...1] [--language <code>]
                   [--sample-text default|latin]
           Flayer --render-ui --list
    A surface name may end in * to select a group (for example inspector-*).
    --language sets the interface language of the whole run, formatting locale included (\(FlayerL10n.Language.allCases.map(\.rawValue).joined(separator: ", "))); the code
    is appended to each file name (home-many--dark--de) and recorded in the picture's JSON. Without it the run is in the source language and the names do not change.
    --sample-text chooses the language of the invented sample data (file names, titles, overviews, cast, chapters, folders); the interface language is
    separate. default keeps the Chinese texts; latin shows invented English ones, so pictures for an English page hold no Chinese file names. latin is recorded in
    each picture's JSON ("sampleText"); the file names do not change, and a run without the option or with default writes exactly what it always wrote.
    The accessibility flags and --text-size (a step of the interface text size setting, by its name above or by its Chinese title)
    apply to the whole run; each is recorded in the picture's JSON and adds a suffix to the file name (home-many--light--reduce-transparency).
    """

    var list = false
    var out: URL?
    var surfaces: [String] = []
    var appearances: [Appearance] = Appearance.allCases
    var size: CGSize?
    /// Inspection aid: every surface, also one with a fixed size, is laid out this tall so that a long scrolling pane shows all its rows.
    var height: CGFloat?
    var reduceMotion = false
    var reduceTransparency = false
    var increaseContrast = false
    /// 界面文字大小 for the run; nil leaves the standard size.
    var textSize: FlayerTextSize?
    /// Draw the pre-macOS 26 material branches instead of Liquid Glass.
    var legacyMaterials = false
    /// Where the `home-launch` surface freezes the launch moment, as a fraction of its length.
    var launchProgress = 0.5
    /// The interface language of the run; nil leaves the source language (Simplified Chinese) and adds nothing to the file names.
    var language: FlayerL10n.Language?
    /// The language of the invented sample data for the run (`--sample-text`); `.default` keeps the Chinese texts.
    var sampleText: FlayerRenderSampleText.Mode = .default

    /// `arguments` may start with `--render-ui`; the flag itself is skipped. `knownSurfaces` validates `--surface`.
    static func parse(_ arguments: [String], knownSurfaces: [String]) throws -> FlayerRenderOptions {
        var options = FlayerRenderOptions()
        var index = 0
        func value(for flag: String) throws -> String {
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw ParseError(description: "\(flag) needs a value") }
            return arguments[index]
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--render-ui": break
            case "--list": options.list = true
            case "--out":
                let path = try value(for: argument)
                guard !path.contains("\0"), !path.isEmpty else { throw ParseError(description: "--out is not a usable path") }
                options.out = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            case "--surface":
                let name = try value(for: argument)
                guard !matching(name, in: knownSurfaces).isEmpty else { throw ParseError(description: "unknown surface \"\(name)\" (see --list)") }
                options.surfaces.append(name)
            case "--appearance":
                let text = try value(for: argument)
                switch text {
                case "both": options.appearances = Appearance.allCases
                case "light": options.appearances = [.light]
                case "dark": options.appearances = [.dark]
                default: throw ParseError(description: "--appearance must be light, dark or both, not \"\(text)\"")
                }
            case "--size":
                let text = try value(for: argument)
                let parts = text.lowercased().split(separator: "x", omittingEmptySubsequences: false).map { Double($0) }
                guard parts.count == 2, let width = parts[0], let height = parts[1], width >= 200, height >= 100, width <= 6000, height <= 4000 else {
                    throw ParseError(description: "--size must be WxH in points, between 200x100 and 6000x4000, not \"\(text)\"")
                }
                options.size = CGSize(width: width, height: height)
            case "--height":
                let text = try value(for: argument)
                guard let height = Double(text), height >= 100, height <= 8000 else {
                    throw ParseError(description: "--height must be points between 100 and 8000, not \"\(text)\"")
                }
                options.height = height
            case "--reduce-motion": options.reduceMotion = true
            case "--reduce-transparency": options.reduceTransparency = true
            case "--increase-contrast": options.increaseContrast = true
            case "--text-size":
                let text = try value(for: argument)
                guard let size = FlayerTextSize.allCases.first(where: { $0.rawValue == text || $0.title == text }) else {
                    throw ParseError(description: "--text-size must be one of \(FlayerTextSize.allCases.map(\.rawValue).joined(separator: ", ")), not \"\(text)\"")
                }
                options.textSize = size
            case "--legacy-materials": options.legacyMaterials = true
            case "--language":
                let text = try value(for: argument)
                guard let language = FlayerL10n.Language.allCases.first(where: { $0.rawValue.lowercased() == text.lowercased() }) else {
                    throw ParseError(description: "--language must be one of \(FlayerL10n.Language.allCases.map(\.rawValue).joined(separator: ", ")), not \"\(text)\"")
                }
                options.language = language
            case "--sample-text":
                let text = try value(for: argument)
                guard let mode = FlayerRenderSampleText.Mode(rawValue: text) else {
                    throw ParseError(description: "--sample-text must be one of \(FlayerRenderSampleText.Mode.allCases.map(\.rawValue).joined(separator: ", ")), not \"\(text)\"")
                }
                options.sampleText = mode
            case "--launch-progress":
                let text = try value(for: argument)
                guard let progress = Double(text), (0...1).contains(progress) else {
                    throw ParseError(description: "--launch-progress must be a number from 0 to 1, not \"\(text)\"")
                }
                options.launchProgress = progress
            default:
                throw ParseError(description: "unknown option \(argument)")
            }
            index += 1
        }
        if !options.list, options.out == nil { throw ParseError(description: "--out <dir> is required") }
        return options
    }

    /// The language `--language` names, found without parsing the rest (the surface list needed for parsing already shows text, so the
    /// language has to be known first). nil when the flag is absent or its value is not a language; `parse` reports the latter.
    static func languageArgument(in arguments: [String]) -> FlayerL10n.Language? {
        guard let index = arguments.firstIndex(of: "--language"), index + 1 < arguments.count else { return nil }
        return FlayerL10n.Language.allCases.first { $0.rawValue.lowercased() == arguments[index + 1].lowercased() }
    }

    /// The sample-text mode `--sample-text` names, found without parsing the rest: the surface list is made before the options are parsed and
    /// some surfaces read their texts at that moment, so the mode has to be known first. `.default` when the flag is absent or its value is
    /// not a mode; `parse` reports the latter.
    static func sampleTextArgument(in arguments: [String]) -> FlayerRenderSampleText.Mode {
        guard let index = arguments.firstIndex(of: "--sample-text"), index + 1 < arguments.count else { return .default }
        return FlayerRenderSampleText.Mode(rawValue: arguments[index + 1]) ?? .default
    }

    /// The variants this run asks for, in file-name order: `reduce-motion`, `reduce-transparency`, `increase-contrast`, `text-size-<step>`.
    var accessibilityFlags: [String] {
        var flags: [String] = []
        if reduceMotion { flags.append("reduce-motion") }
        if reduceTransparency { flags.append("reduce-transparency") }
        if increaseContrast { flags.append("increase-contrast") }
        if let textSize { flags.append("text-size-\(textSize.rawValue)") }
        return flags
    }

    /// What the run forces for the whole process: the explicit values, so that a picture never depends on the machine's own settings.
    var accessibilityOverride: FlayerAccessibilityOverride {
        FlayerAccessibilityOverride(reduceMotion: reduceMotion, reduceTransparency: reduceTransparency, increaseContrast: increaseContrast)
    }

    /// Names selected by `pattern`: an exact name, or a prefix when the pattern ends in `*`.
    static func matching(_ pattern: String, in names: [String]) -> [String] {
        if pattern.hasSuffix("*") { return names.filter { $0.hasPrefix(String(pattern.dropLast())) } }
        return names.filter { $0 == pattern }
    }

    /// The surfaces to render, in registry order.
    func selectedNames(from names: [String]) -> [String] {
        guard !surfaces.isEmpty else { return names }
        let chosen = Set(surfaces.flatMap { Self.matching($0, in: names) })
        return names.filter(chosen.contains)
    }
}
