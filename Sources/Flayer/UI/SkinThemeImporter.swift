import Foundation
import AppKit
import ImageIO

// MARK: - Classic .dsf skin importer
//
// Classic skins are ZIP archives whose layout language is a platform-specific
// text format:
//   * XML entry points (VideoSkin.xml, AudioSkin.xml, ChildSkin.xml, ...)
//   * text fragments included with #include (Common.txt, TopCommon.txt,
//     BottomVideo.txt, BottomVod.txt, BottomLeft.txt, Right.txt, ...)
//   * images sliced by pixel coordinates (Main.png, PlayList.png, Slider.png)
//
// The format has #if/#else/#endif conditionals for Touch/device variants. We
// evaluate the ones we can (Touch branches are skipped, VideoSkin is selected)
// and map portable data to a native Theme:
//   * control bar height, title bar height, button size, margins, fonts, slider
//     metrics from the layout tags
//   * palette colors from Main.png sampled at the ColorX/ColorY coordinates the
//     skin itself references (the palette is embedded in the skin image)
//   * images extracted for optional artwork (not composited pixel-perfectly)
//
// Unsupported platform-specific elements are counted and reported in the theme
// diagnostics instead of being silently dropped. The importer never throws on
// unknown layouts; it returns derived defaults plus diagnostics.

enum SkinThemeImporter {

    struct ParsedSkin {
        var skinName: String?
        var skinWidthLimit: Double?
        var titleBarHeight: Double?
        var controlBarHeight: Double?
        var buttonSize: Double?
        var buttonSpacing: Double?
        var horizontalMargin: Double?
        var fontSize: Double?
        var smallFontSize: Double?
        var titleFontSize: Double?
        var sliderHeight: Double?
        var sliderThumbSize: Double?
        var fontName: String?
        var foreground: String?
        var accent: String?
        var control: String?
        var titleBar: String?
        var playlistBackground: String?
        var playlistText: String?
        var sliderTrack: String?
        var sliderThumb: String?
        var mainImage: URL?
        var controlImage: URL?
        var playlistImage: URL?
        var logoImage: URL?
        var unsupportedElementCount: Int = 0
        var diagnostics: [String] = []
    }

    // MARK: Entry point

    static func parse(directory: URL) -> ParsedSkin {
        var parsed = ParsedSkin()
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let byName = Dictionary(files.map { ($0.lastPathComponent.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

        let skinXML = pickSkinXML(from: files, byName: byName)
        let skinName = skinXML?.deletingPathExtension().lastPathComponent
        parsed.skinName = skinName
        if let skinXML {
            parsed.diagnostics.append("Skin entry point: " + skinXML.lastPathComponent)
        } else {
            parsed.diagnostics.append("No *Skin.xml entry point found; scanning raw TXT layout files.")
        }

        let textFiles = layoutTextFiles(byName: byName, hasVideoSkin: skinXML != nil)
        guard !textFiles.isEmpty else {
            parsed.diagnostics.append("No classic layout text files (Common.txt/BottomVideo.txt) found.")
            parsed.unsupportedElementCount += 1
            return parsed
        }

        var combined = ""
        for file in textFiles {
            guard let raw = readText(file) else { continue }
            combined += preprocess(raw, skinName: skinName) + "\n"
        }
        let scanner = SkinScanner(text: combined)
        let tags = scanner.tags()
        parsed.diagnostics.append("Parsed " + String(tags.count) + " layout tags from " + String(textFiles.count) + " layout file(s).")

        // Main skin image and width limit.
        if let mainArea = tags.first(where: { $0.name == "MainSkinArea" || $0.name == "MainSkinAreaOscFrame" || $0.name == "MainSkinAreaOscInside" }) {
            if let image = mainArea.attrs["Image"], let url = byName[image.lowercased()] {
                parsed.mainImage = url
            }
            if let width = mainArea.double("WidthLimit") {
                parsed.skinWidthLimit = width
            }
        }
        if parsed.mainImage == nil { parsed.mainImage = byName["main.png"] }
        parsed.controlImage = byName["control.png"]
        parsed.playlistImage = byName["playlist.png"]
        parsed.logoImage = byName["logo.png"]

        // Title bar strip.
        if let title = tags.first(where: { $0.name == "Static" && $0.attrs["IsTitleBar"] == "1" }) {
            parsed.titleBarHeight = title.double("Height") ?? title.double("ImageHeight")
        }

        // Bottom control bar: the largest bottom-aligned Static with a sane height.
        let bottomCandidates = tags.filter {
            $0.name == "Static" && $0.attrs["Align"] == "Bottom"
                && ($0.double("Height") ?? 0) >= 16 && ($0.double("Height") ?? 0) <= 160
        }
        guard let bottom = bottomCandidates.max(by: { ($0.double("Height") ?? 0) < ($1.double("Height") ?? 0) }) else {
            parsed.diagnostics.append("Bottom control bar layout not found; default metrics used.")
            parsed.unsupportedElementCount += 1
            return parsed
        }

        parsed.controlBarHeight = bottom.double("Height") ?? bottom.double("ImageHeight")
        parsed.horizontalMargin = bottom.double("LeftMargin")
        let blockTags = scanner.block(startingAt: bottom).tags()
        let buttons = blockTags.filter { $0.name == "Button" }
        let widths = buttons.compactMap { $0.double("Width") }.filter { $0 > 10 && $0 < 120 }
        if let width = widths.first {
            parsed.buttonSize = width
        }
        if widths.count > 1 {
            let sorted = widths.sorted()
            let gaps = zip(sorted, sorted.dropFirst()).map { $1 - $0 }.filter { $0 > 0 }
            parsed.buttonSpacing = gaps.first.map { max(2, min(12, $0)) } ?? 4
        }
        let labels = blockTags.filter { $0.name == "Label" }
        parsed.fontSize = labels.compactMap { $0.double("FontSize") }.max()
        parsed.smallFontSize = labels.compactMap { $0.double("FontSize") }.min()
        parsed.fontName = labels.compactMap { $0.attrs["FontName"] }.first { !$0.hasPrefix("#") }
        let sliders = blockTags.filter { $0.name == "Slider" }
        parsed.sliderHeight = sliders.compactMap { $0.double("ImageHeight") }.first
        parsed.sliderThumbSize = sliders.compactMap { $0.double("ThumbWidth") }.first
        parsed.unsupportedElementCount += blockTags.filter { tag in
            ["ImageReplace", "AltImage", "Advert", "Seamless"].contains { prefix in
                tag.attrs.keys.contains { $0.hasPrefix(prefix) }
            }
        }.count

        // Palette sampling from the skin's main image.
        if let mainImage = parsed.mainImage, let sampler = SkinColorSampler(url: mainImage) {
            var sampled = 0
            if let label = labels.first(where: { $0.double("ColorX") != nil && $0.double("ColorY") != nil }),
               let x = label.double("ColorX"), let y = label.double("ColorY"),
               let color = sampler.sample(x: Int(x), y: Int(y)) {
                parsed.foreground = color
                sampled += 1
            }
            if let label = labels.first(where: { $0.double("OverColorX") != nil && $0.double("OverColorY") != nil }),
               let x = label.double("OverColorX"), let y = label.double("OverColorY"),
               let color = sampler.sample(x: Int(x), y: Int(y)) {
                parsed.accent = color
                sampled += 1
            }
            if let left = bottom.double("ImageLeft"), let top = bottom.double("ImageTop"),
               let width = bottom.double("ImageWidth"), let height = bottom.double("ImageHeight") {
                let rect = CGRect(x: left, y: top, width: width, height: height)
                if let color = sampler.sampleAverage(in: rect) {
                    parsed.control = color
                    sampled += 1
                }
            }
            if let slider = sliders.first,
               let backX = slider.double("BackImageLeft"), let backY = slider.double("BackImageTop"),
               let color = sampler.sample(x: Int(backX) + 4, y: Int(backY) + 2) {
                parsed.sliderTrack = color
                sampled += 1
            }
            if let slider = sliders.first,
               let thumbX = slider.double("ThumbImageLeft"), let thumbY = slider.double("ThumbImageTop"),
               let color = sampler.sample(x: Int(thumbX) + 2, y: Int(thumbY) + 2) {
                parsed.sliderThumb = color
                sampled += 1
            }
            if let title = tags.first(where: { $0.name == "Static" && $0.attrs["IsTitleBar"] == "1" }),
               let left = title.double("ImageLeft"), let top = title.double("ImageTop") {
                parsed.titleBar = sampler.sample(x: Int(left) + 8, y: Int(top) + 1)
            }
            if sampled > 0 {
                parsed.diagnostics.append("Sampled " + String(sampled) + " palette colors from " + mainImage.lastPathComponent + ".")
            } else {
                parsed.diagnostics.append("Could not sample palette colors from " + mainImage.lastPathComponent + "; using derived colors.")
            }
        }

        if let playlistImage = parsed.playlistImage, let sampler = SkinColorSampler(url: playlistImage) {
            if let color = sampler.sample(x: 400, y: 300, radius: 4) ?? sampler.sample(x: 334, y: 240, radius: 4) {
                parsed.playlistBackground = color
            }
            if let color = sampler.sample(x: 200, y: 100, radius: 3) {
                parsed.playlistText = color
            }
        }

        if let height = parsed.controlBarHeight {
            parsed.diagnostics.append("Control bar height " + String(Int(height)) + "px taken from the Bottom layout.")
        }
        if let fontName = parsed.fontName, let fontSize = parsed.fontSize {
            parsed.diagnostics.append("Layout font " + fontName + " " + String(Int(fontSize)) + "px mapped to the macOS system UI font.")
        }
        if parsed.unsupportedElementCount > 0 {
            parsed.diagnostics.append("Skipped " + String(parsed.unsupportedElementCount) + " image-sliced/3D/touch layout elements (not portable to AppKit).")
        }
        parsed.diagnostics.append("Bitmap control compositing is not applied; colors, metrics and fonts are mapped.")
        return parsed
    }

    // MARK: Theme construction

    static func theme(from parsed: ParsedSkin, name: String, displayName: String) -> Theme {
        var theme = Theme()
        theme.name = name
        theme.displayName = displayName
        theme.source = .dsf
        theme.assets.skinName = parsed.skinName
        theme.assets.skinWidthLimit = parsed.skinWidthLimit
        theme.assets.fontName = parsed.fontName ?? "system"

        let control = parsed.control ?? "#1E1E1E"
        let dark = ThemeColorHex.luminance(control) < 0.5
        theme.dark = dark

        theme.colors.control = control
        theme.colors.controlHover = ThemeColorHex.lighten(control, dark ? 0.12 : 0.06)
        theme.colors.controlPressed = ThemeColorHex.darken(control, dark ? 0.18 : 0.05)
        theme.colors.controlBorder = ThemeColorHex.blend(control, parsed.foreground ?? "#888888", 0.22)
        theme.colors.background = dark ? "#000000" : ThemeColorHex.darken(control, 0.04)
        theme.colors.videoBackground = "#000000"
        theme.colors.foreground = parsed.foreground ?? (dark ? "#F0F0F0" : "#1F2328")
        theme.colors.secondaryText = ThemeColorHex.blend(theme.colors.foreground, theme.colors.background, 0.45)
        theme.colors.accent = parsed.accent ?? "#FAE100"
        theme.colors.accentText = ThemeColorHex.contrastingText(on: theme.colors.accent)
        theme.colors.titleBar = parsed.titleBar ?? control
        theme.colors.titleBarText = theme.colors.foreground
        theme.colors.playlistBackground = parsed.playlistBackground ?? ThemeColorHex.blend(control, "#000000", dark ? 0.25 : 0.06)
        theme.colors.playlistHeader = ThemeColorHex.darken(theme.colors.playlistBackground, 0.12)
        theme.colors.playlistSelection = ThemeColorHex.blend(theme.colors.accent, control, 0.55)
        theme.colors.playlistText = parsed.playlistText ?? theme.colors.foreground
        theme.colors.playlistSecondaryText = ThemeColorHex.blend(theme.colors.playlistText, theme.colors.playlistBackground, 0.45)
        theme.colors.playlistBorder = ThemeColorHex.blend(control, theme.colors.foreground, 0.18)
        theme.colors.sliderTrack = parsed.sliderTrack ?? ThemeColorHex.lighten(control, 0.18)
        theme.colors.sliderBuffered = ThemeColorHex.lighten(control, 0.30)
        theme.colors.sliderThumb = parsed.sliderThumb ?? theme.colors.foreground
        theme.colors.osdBackground = dark ? "#000000D9" : "#1F2328E6"
        theme.colors.osdForeground = "#FFFFFF"
        theme.colors.osdAccent = theme.colors.accent
        theme.colors.menuBackground = ThemeColorHex.lighten(control, dark ? 0.06 : 0.02)
        theme.colors.menuText = theme.colors.foreground
        theme.colors.menuHover = ThemeColorHex.lighten(control, 0.18)
        theme.colors.subtitleText = "#FFFFFF"
        theme.colors.subtitleOutline = "#000000"
        theme.colors.shadow = "#000000CC"

        // Metrics with macOS usability floors.
        if let height = parsed.controlBarHeight {
            theme.metrics.controlBarHeight = max(44, min(76, height))
            theme.metrics.miniControlBarHeight = max(38, min(52, height - 8))
        }
        if let button = parsed.buttonSize {
            theme.metrics.buttonSize = max(22, min(34, button))
        }
        if let spacing = parsed.buttonSpacing {
            theme.metrics.buttonSpacing = max(4, spacing)
        }
        if let margin = parsed.horizontalMargin {
            theme.metrics.horizontalMargin = max(6, min(20, margin))
        }
        if let font = parsed.fontSize {
            theme.metrics.fontSize = max(10, min(15, font + 1))
            theme.metrics.smallFontSize = max(9, theme.metrics.fontSize - 2)
            theme.metrics.titleFontSize = theme.metrics.fontSize + 1
            theme.metrics.osdFontSize = theme.metrics.fontSize + 2
        }
        if let slider = parsed.sliderHeight {
            theme.metrics.sliderHeight = max(3, min(8, slider / 2))
        }
        if let thumb = parsed.sliderThumbSize {
            theme.metrics.sliderThumbSize = max(9, min(16, thumb))
        }
        theme.metrics.titleBarHeight = max(26, min(40, parsed.titleBarHeight ?? (theme.metrics.controlBarHeight - 20)))
        theme.metrics.cornerRadius = dark ? 2 : 4
        return theme
    }

    // MARK: File selection / preprocessing

    private static func pickSkinXML(from files: [URL], byName: [String: URL]) -> URL? {
        if let video = byName["videoskin.xml"] { return video }
        let xmls = files.filter { $0.pathExtension.lowercased() == "xml" }
        if let containing = xmls.first(where: { readText($0)?.contains("MainSkinArea") == true }) {
            return containing
        }
        return nil
    }

    private static func layoutTextFiles(byName: [String: URL], hasVideoSkin: Bool) -> [URL] {
        let order = ["common.txt", "topcommon.txt", "top.txt",
                     hasVideoSkin ? "bottomvideo.txt" : "bottomaudio.txt",
                     "bottomvod.txt", "bottomleft.txt", "right.txt", "rightattach.txt"]
        var result: [URL] = []
        for name in order {
            if let url = byName[name] { result.append(url) }
        }
        return result
    }

    private static func readText(_ url: URL) -> String? {
        if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        if let text = try? String(contentsOf: url, encoding: .isoLatin1) { return text }
        if let data = try? Data(contentsOf: url) { return String(decoding: data, as: UTF8.self) }
        return nil
    }

    /// Removes #include directives and evaluates the simple #if expressions that
    /// guard touch and device skin branches.
    private static func preprocess(_ text: String, skinName: String?) -> String {
        var stack: [Bool] = []
        var output: [String] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for rawLine in lines {
            var line = rawLine
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#include") { continue }
            if trimmed.hasPrefix("#if<") || trimmed.hasPrefix("#if ") {
                stack.append(evaluate(condition: trimmed.replacingOccurrences(of: "#if", with: ""), skinName: skinName))
                continue
            }
            if trimmed.hasPrefix("#else") {
                if let last = stack.indices.last { stack[last].toggle() }
                continue
            }
            if trimmed.hasPrefix("#endif") {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            if let range = line.range(of: "#if<") {
                let condition = String(line[range.upperBound...].prefix(while: { $0 != ">" }))
                line = String(line[..<range.lowerBound])
                if !evaluate(condition: "<" + condition + ">", skinName: skinName) { continue }
            }
            if stack.allSatisfy({ $0 }) {
                output.append(line)
            }
        }
        return output.joined(separator: "\n")
    }

    private static func evaluate(condition: String, skinName: String?) -> Bool {
        let lowered = condition.lowercased()
        if lowered.contains("touch") { return false }
        if lowered.contains("skinname==videoskin") { return skinName?.lowercased() == "videoskin" }
        if lowered.contains("skinname==audioskin") { return skinName?.lowercased() == "audioskin" }
        if lowered.contains("skinname!=wdmskin") { return skinName?.lowercased() != "wdmskin" }
        if lowered.contains("playertype!=1") { return true }
        return true
    }
}

// MARK: - Color sampler

/// Reads a PNG/BMP skin image once and samples palette colors from it. Using
/// CGImageSource avoids NSImage locking and keeps pixel indexing top-left based
/// (the coordinate system classic layout files use).
private final class SkinColorSampler {
    private let width: Int
    private let height: Int
    private let bytes: [UInt8]

    init?(url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: &buffer, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(h))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        width = w
        height = h
        bytes = buffer
    }

    /// Samples the average of opaque pixels around (x, y) in the skin's
    /// top-left based coordinate system.
    func sample(x: Int, y: Int, radius: Int = 2) -> String? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        var r = 0.0, g = 0.0, b = 0.0, count = 0.0
        for dy in -radius...radius {
            for dx in -radius...radius {
                let px = x + dx, py = y + dy
                guard px >= 0, py >= 0, px < width, py < height else { continue }
                let index = (py * width + px) * 4
                let alpha = Double(bytes[index + 3]) / 255
                guard alpha > 0.05 else { continue }
                r += Double(bytes[index]) / 255 / alpha
                g += Double(bytes[index + 1]) / 255 / alpha
                b += Double(bytes[index + 2]) / 255 / alpha
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return ThemeColorHex.string(r: r / count, g: g / count, b: b / count)
    }

    func sampleAverage(in rect: CGRect) -> String? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        return sample(x: Int(rect.midX), y: Int(rect.midY), radius: 3)
    }
}

// MARK: - Layout tag scanner

private final class SkinScanner {
    struct Tag {
        let name: String
        let attrs: [String: String]
        let range: NSRange

        func double(_ key: String) -> Double? {
            guard let value = attrs[key] else { return nil }
            return Double(value.trimmingCharacters(in: .whitespaces))
        }
    }

    private let text: NSString

    init(text: String) {
        self.text = text as NSString
    }

    func tags() -> [Tag] {
        guard let regex = try? NSRegularExpression(
            pattern: "<([A-Za-z][A-Za-z0-9_]*)((?:\\s+[A-Za-z_][A-Za-z0-9_:]*\\s*=\\s*'[^']*')*)\\s*/?>",
            options: [.dotMatchesLineSeparators]) else { return [] }
        let attrRegex = try? NSRegularExpression(pattern: "([A-Za-z_][A-Za-z0-9_:]*)\\s*=\\s*'([^']*)'", options: [])
        let haystack = text as String
        let matches = regex.matches(in: haystack, options: [], range: NSRange(location: 0, length: text.length))
        return matches.compactMap { match -> Tag? in
            guard match.numberOfRanges >= 3 else { return nil }
            let name = text.substring(with: match.range(at: 1))
            let attributeText = text.substring(with: match.range(at: 2))
            var attrs: [String: String] = [:]
            if let attrRegex {
                let attributeString = attributeText as NSString
                let attrMatches = attrRegex.matches(in: attributeText, options: [],
                                                    range: NSRange(location: 0, length: attributeString.length))
                for attrMatch in attrMatches where attrMatch.numberOfRanges >= 3 {
                    attrs[attributeString.substring(with: attrMatch.range(at: 1))] = attributeString.substring(with: attrMatch.range(at: 2))
                }
            }
            return Tag(name: name, attrs: attrs, range: match.range)
        }
    }

    func block(startingAt tag: Tag) -> SkinScanner {
        let maxEnd = min(text.length, tag.range.location + tag.range.length + 30_000)
        let start = tag.range.location + tag.range.length
        let searchRange = NSRange(location: start, length: max(0, maxEnd - start))
        let closing = text.range(of: "</Static>", options: [], range: searchRange)
        let blockEnd = closing.location == NSNotFound ? start : closing.location + closing.length
        let blockRange = NSRange(location: tag.range.location, length: max(0, blockEnd - tag.range.location))
        return SkinScanner(text: text.substring(with: blockRange))
    }
}
