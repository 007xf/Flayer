import Foundation
import AppKit
import Combine

// MARK: - Theme model
//
// Native macOS theme model. It is intentionally close to the
// classic skin format (*.dsf): a ZIP archive holding
// layout descriptor text files (Common.txt, TopCommon.txt, BottomVideo.txt),
// XML entry points (VideoSkin.xml, AudioSkin.xml) and images (Main.png,
// PlayList.png, Slider.png, ...).
//
// The bundled JSON themes under Resources/Themes are the primary format. The
// .dsf importer in SkinThemeImporter.swift maps what is portable: colors
// sampled from the skin palette, control metrics, fonts and widths. Full bitmap
// control compositing is not reproduced because classic layout language is
// platform-specific.

public enum ThemeSource: String, Codable, CaseIterable {
    case builtIn, json, dsf
}

public struct ThemeColors: Codable, Equatable {
    public var background: String = "#14161A"
    public var videoBackground: String = "#000000"
    public var foreground: String = "#ECEFF4"
    public var secondaryText: String = "#9AA3AE"
    public var accent: String = "#4EA1FF"
    public var accentText: String = "#0B1220"
    public var control: String = "#1E2229"
    public var controlHover: String = "#2A303A"
    public var controlPressed: String = "#151A21"
    public var controlBorder: String = "#303844"
    public var titleBar: String = "#181C22"
    public var titleBarText: String = "#E6EAF0"
    public var playlistBackground: String = "#171A20"
    public var playlistHeader: String = "#1E2229"
    public var playlistSelection: String = "#2C3B52"
    public var playlistText: String = "#DCE2EA"
    public var playlistSecondaryText: String = "#8B95A3"
    public var playlistBorder: String = "#2A313C"
    public var sliderTrack: String = "#3A4450"
    public var sliderBuffered: String = "#5B6878"
    public var sliderThumb: String = "#E8EDF4"
    public var osdBackground: String = "#0B0D10CC"
    public var osdForeground: String = "#FFFFFF"
    public var osdAccent: String = "#4EA1FF"
    public var menuBackground: String = "#1C2027"
    public var menuText: String = "#E6EAF0"
    public var menuHover: String = "#2C3644"
    public var subtitleText: String = "#FFFFFF"
    public var subtitleOutline: String = "#000000"
    public var error: String = "#FF6B6B"
    public var success: String = "#6FD68A"
    public var shadow: String = "#000000AA"
}

public struct ThemeMetrics: Codable, Equatable {
    public var controlBarHeight: Double = 64
    public var miniControlBarHeight: Double = 46
    public var titleBarHeight: Double = 34
    public var buttonSize: Double = 30
    public var buttonSpacing: Double = 12
    public var horizontalMargin: Double = 14
    public var verticalMargin: Double = 8
    public var cornerRadius: Double = 8
    public var sliderHeight: Double = 5
    public var sliderThumbSize: Double = 13
    public var playlistRowHeight: Double = 30
    public var fontSize: Double = 12
    public var smallFontSize: Double = 10
    public var titleFontSize: Double = 13
    public var osdFontSize: Double = 15
    public var playlistWidth: Double = 300
    public var overlayOpacity: Double = 0.9
    public var iconSize: Double = 16
    public var controlBarMinWidth: Double = 420
}

public struct ThemeAssets: Codable, Equatable {
    /// Absolute paths extracted from an imported skin, if any.
    public var backgroundImage: String?
    public var controlImage: String?
    public var playlistImage: String?
    public var logoImage: String?
    public var iconPack: String = "new"
    /// Font family requested by the skin. "system" means the macOS system font.
    public var fontName: String = "system"
    public var skinName: String?
    public var skinWidthLimit: Double?
}

public struct Theme: Codable, Equatable, Identifiable {
    public var schemaVersion: Int = 1
    public var name: String = "default"
    public var displayName: String = "Default Dark"
    public var dark: Bool = true
    public var source: ThemeSource = .builtIn
    public var colors: ThemeColors = ThemeColors()
    public var metrics: ThemeMetrics = ThemeMetrics()
    public var assets: ThemeAssets = ThemeAssets()
    public var diagnostics: [String] = []

    public var id: String { name }

    public static let fallback = Theme()

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decode(Int.self, forKey: .schemaVersion)) ?? 1
        name = (try? container.decode(String.self, forKey: .name)) ?? "custom"
        displayName = (try? container.decode(String.self, forKey: .displayName)) ?? name
        dark = (try? container.decode(Bool.self, forKey: .dark)) ?? true
        source = (try? container.decode(ThemeSource.self, forKey: .source)) ?? .json
        colors = (try? container.decode(ThemeColors.self, forKey: .colors)) ?? ThemeColors()
        metrics = (try? container.decode(ThemeMetrics.self, forKey: .metrics)) ?? ThemeMetrics()
        assets = (try? container.decode(ThemeAssets.self, forKey: .assets)) ?? ThemeAssets()
        diagnostics = (try? container.decode([String].self, forKey: .diagnostics)) ?? []
    }
}

public struct ThemeInfo: Identifiable, Hashable {
    public let name: String
    public let displayName: String
    public let dark: Bool
    public let source: ThemeSource
    public let diagnostics: [String]
    public let url: URL?

    public var id: String { name }
    public var isBuiltIn: Bool { source == .builtIn }
}

public enum ThemeError: LocalizedError {
    case unreadableTheme(String)
    case archiveFailed(String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableTheme(let message): return "Unreadable theme: " + message
        case .archiveFailed(let message): return "Skin archive could not be extracted: " + message
        case .decodeFailed(let message): return "Theme JSON could not be decoded: " + message
        }
    }
}

// MARK: - Color helpers

/// Small hex color toolkit shared by the theme loader and the skin importer.
enum ThemeColorHex {
    static func components(_ hex: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6 || text.count == 8 else { return nil }
        guard let value = UInt64(text, radix: 16) else { return nil }
        if text.count == 6 {
            return (Double((value >> 16) & 0xFF) / 255,
                    Double((value >> 8) & 0xFF) / 255,
                    Double(value & 0xFF) / 255, 1)
        }
        return (Double((value >> 24) & 0xFF) / 255,
                Double((value >> 16) & 0xFF) / 255,
                Double((value >> 8) & 0xFF) / 255,
                Double(value & 0xFF) / 255)
    }

    static func string(r: Double, g: Double, b: Double, a: Double = 1) -> String {
        func clamp(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", clamp(r), clamp(g), clamp(b))
        }
        return String(format: "#%02X%02X%02X%02X", clamp(r), clamp(g), clamp(b), clamp(a))
    }

    static func luminance(_ hex: String) -> Double {
        guard let c = components(hex) else { return 0 }
        return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
    }

    static func blend(_ lhs: String, _ rhs: String, _ t: Double) -> String {
        guard let a = components(lhs), let b = components(rhs) else { return lhs }
        let k = min(max(t, 0), 1)
        return string(r: a.r + (b.r - a.r) * k,
                      g: a.g + (b.g - a.g) * k,
                      b: a.b + (b.b - a.b) * k,
                      a: a.a + (b.a - a.a) * k)
    }

    static func lighten(_ hex: String, _ amount: Double) -> String {
        blend(hex, "#FFFFFF", amount)
    }

    static func darken(_ hex: String, _ amount: Double) -> String {
        blend(hex, "#000000", amount)
    }

    static func contrastingText(on hex: String) -> String {
        luminance(hex) > 0.55 ? "#101114" : "#FFFFFF"
    }
}

// MARK: - Theme manager

/// Owns the active theme and the theme catalog (bundled JSON + imported skins).
/// AppState creates this instance and calls apply(themeNamed:) whenever the
/// settings change.
@MainActor
public final class ThemeManager: ObservableObject {
    public static let builtInNames = ["default", "light", "classic"]

    @Published public private(set) var current: Theme
    @Published public private(set) var availableThemes: [ThemeInfo] = []
    @Published public private(set) var importedThemes: [ThemeInfo] = []
    @Published public private(set) var lastImportDiagnostics: [String] = []
    @Published public private(set) var lastImportError: String?
    @Published public private(set) var themesDirectory: URL

    private var themesByName: [String: Theme] = [:]
    private var bundledLoadDiagnostics: [String] = []

    public init() {
        let support = Self.makeSupportDirectory()
        self.themesDirectory = support
        self.current = Theme.fallback
        reload()
    }

    // MARK: Catalog

    public func theme(named name: String) -> Theme? {
        themesByName[name]
    }

    public func apply(themeNamed name: String) {
        guard let theme = themesByName[name] ?? themesByName["default"] else {
            current = .fallback
            return
        }
        guard theme != current else { return }
        current = theme
        Log.ui.debug("Applied theme \(theme.name, privacy: .public) (\(theme.source.rawValue, privacy: .public))")
    }

    public func reload() {
        var loaded: [String: Theme] = [:]
        var diagnostics: [String] = []

        for url in bundledThemeURLs() {
            do {
                var theme = try decodeTheme(at: url)
                theme.source = .builtIn
                loaded[theme.name] = theme
            } catch {
                diagnostics.append("Bundled theme \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        for name in Self.builtInNames where loaded[name] == nil {
            loaded[name] = Self.fallbackTheme(named: name)
            diagnostics.append("Bundled theme '" + name + "' missing; using built-in fallback.")
        }

        var imported: [ThemeInfo] = []
        for url in importedThemeURLs() {
            do {
                var theme = try decodeTheme(at: url)
                if theme.source == .builtIn { theme.source = .json }
                loaded[theme.name] = theme
                imported.append(Self.info(for: theme, url: url))
            } catch {
                diagnostics.append("Imported theme \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        themesByName = loaded
        importedThemes = imported.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        rebuildAvailableThemes()
        bundledLoadDiagnostics = diagnostics
        lastImportDiagnostics = diagnostics
        current = loaded[current.name] ?? loaded["default"] ?? .fallback
    }

    private func rebuildAvailableThemes() {
        let builtIns = Self.builtInNames.compactMap { name -> ThemeInfo? in
            guard let theme = themesByName[name] else { return nil }
            return Self.info(for: theme, url: nil)
        }
        availableThemes = builtIns + importedThemes
    }

    public var bundledDiagnostics: [String] { bundledLoadDiagnostics }

    // MARK: Skins

    /// Imports a classic .dsf skin (a ZIP archive) or an already extracted
    /// skin directory. Unrecognised layouts do not throw: the result falls back
    /// to derived defaults and explains why in theme.diagnostics.
    @discardableResult
    public func importSkin(at url: URL) -> Theme {
        lastImportError = nil
        var diagnostics: [String] = []
        let displayName = url.deletingPathExtension().lastPathComponent
        let baseName = uniqueName(Self.sanitize(displayName))

        var workingDirectory: URL?
        var temporaryDirectory: URL?
        if url.hasDirectoryPath || Self.isDirectory(url) {
            workingDirectory = url
            diagnostics.append("Importing extracted skin folder.")
        } else {
            diagnostics.append("Verifying skin archive " + url.lastPathComponent + " ...")
            do {
                let extracted = try SkinArchive.extract(url)
                temporaryDirectory = extracted
                workingDirectory = extracted
                diagnostics.append("Extracted skin archive with " + SkinArchive.lastExtractionTool + ".")
            } catch {
                lastImportError = error.localizedDescription
                diagnostics.append(error.localizedDescription)
            }
        }

        var parsed = SkinThemeImporter.ParsedSkin()
        if let directory = workingDirectory {
            parsed = SkinThemeImporter.parse(directory: directory)
            diagnostics.append(contentsOf: parsed.diagnostics)
        } else {
            diagnostics.append("No layout files readable; theme derived from defaults.")
        }

        var theme = SkinThemeImporter.theme(from: parsed, name: baseName, displayName: displayName)

        if let directory = workingDirectory, let assets = try? copyAssets(from: directory, themeName: baseName) {
            theme.assets.backgroundImage = assets.mainImage?.path
            theme.assets.controlImage = assets.controlImage?.path
            theme.assets.playlistImage = assets.playlistImage?.path
            theme.assets.logoImage = assets.logoImage?.path
            if assets.mainImage != nil {
                diagnostics.append("Extracted skin images for optional artwork use.")
            }
        }

        theme.source = .dsf
        theme.diagnostics = diagnostics
        themesByName[baseName] = theme
        persist(theme)
        importedThemes.append(Self.info(for: theme, url: themesDirectory.appendingPathComponent(baseName + ".json")))
        importedThemes.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        rebuildAvailableThemes()
        lastImportDiagnostics = diagnostics

        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        Log.ui.info("Imported skin \(displayName, privacy: .public) as theme \(baseName, privacy: .public)")
        return theme
    }

    public func deleteImportedTheme(named name: String) {
        guard importedThemes.contains(where: { $0.name == name }) else { return }
        themesByName.removeValue(forKey: name)
        try? FileManager.default.removeItem(at: themesDirectory.appendingPathComponent(name + ".json"))
        try? FileManager.default.removeItem(at: themesDirectory.appendingPathComponent(name + ".assets", isDirectory: true))
        importedThemes.removeAll { $0.name == name }
        rebuildAvailableThemes()
        if current.name == name {
            current = themesByName["default"] ?? .fallback
        }
    }

    public func exportTheme(named name: String, to url: URL) throws {
        guard let theme = themesByName[name] else {
            throw ThemeError.unreadableTheme(name)
        }
        let data = try JSONEncoder.pretty.encode(theme)
        try data.write(to: url, options: .atomic)
    }

    // MARK: Private helpers

    private func persist(_ theme: Theme) {
        do {
            try FileManager.default.createDirectory(at: themesDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder.pretty.encode(theme)
            try data.write(to: themesDirectory.appendingPathComponent(theme.name + ".json"), options: .atomic)
        } catch {
            Log.ui.error("Failed persisting theme: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func uniqueName(_ base: String) -> String {
        guard themesByName[base] != nil else { return base }
        var index = 2
        while themesByName[base + "-" + String(index)] != nil { index += 1 }
        return base + "-" + String(index)
    }

    private func decodeTheme(at url: URL) throws -> Theme {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw ThemeError.unreadableTheme(url.lastPathComponent) }
        do { return try JSONDecoder().decode(Theme.self, from: data) }
        catch { throw ThemeError.decodeFailed(url.lastPathComponent + ": " + error.localizedDescription) }
    }

    private func bundledThemeURLs() -> [URL] {
        var directories: [URL] = []
        let candidates: [URL?] = [
            FlayerResources.bundle.url(forResource: "Themes", withExtension: nil, subdirectory: "Resources"),
            FlayerResources.bundle.resourceURL?.appendingPathComponent("Resources/Themes"),
            FlayerResources.bundle.resourceURL?.appendingPathComponent("Themes"),
            FlayerResources.bundle.url(forResource: "default", withExtension: "json", subdirectory: "Resources/Themes")?.deletingLastPathComponent()
        ]
        for candidate in candidates {
            guard let url = candidate, FileManager.default.fileExists(atPath: url.path) else { continue }
            if !directories.contains(url) { directories.append(url) }
        }
        var files: [URL] = []
        for directory in directories {
            let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            files.append(contentsOf: entries.filter { $0.pathExtension.lowercased() == "json" })
        }
        return files
    }

    private func importedThemeURLs() -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: themesDirectory, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.pathExtension.lowercased() == "json" }
    }

    private struct CopiedAssets {
        var mainImage: URL?
        var controlImage: URL?
        var playlistImage: URL?
        var logoImage: URL?
    }

    private func copyAssets(from directory: URL, themeName: String) throws -> CopiedAssets? {
        let assetsDirectory = themesDirectory.appendingPathComponent(themeName + ".assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true)
        func copy(_ name: String) -> URL? {
            let source = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: source.path) else { return nil }
            let destination = assetsDirectory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.copyItem(at: source, to: destination)
                return destination
            } catch {
                return nil
            }
        }
        let assets = CopiedAssets(
            mainImage: copy("Main.png") ?? copy("main.png"),
            controlImage: copy("Control.png"),
            playlistImage: copy("PlayList.png"),
            logoImage: copy("Logo.png")
        )
        if assets.mainImage == nil && assets.controlImage == nil {
            try? FileManager.default.removeItem(at: assetsDirectory)
            return nil
        }
        return assets
    }

    private static func makeSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer", isDirectory: true)
            .appendingPathComponent("Themes", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func sanitize(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }.reduce(into: "") { $0.append($1) }
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "skin" : trimmed.lowercased()
    }

    private static func info(for theme: Theme, url: URL?) -> ThemeInfo {
        ThemeInfo(name: theme.name, displayName: theme.displayName, dark: theme.dark,
                  source: theme.source, diagnostics: theme.diagnostics, url: url)
    }

    private static func fallbackTheme(named name: String) -> Theme {
        var theme = Theme()
        theme.name = name
        switch name {
        case "light":
            theme.displayName = "Light"
            theme.dark = false
            theme.colors.background = "#F4F5F7"
            theme.colors.foreground = "#1F2328"
            theme.colors.control = "#FFFFFF"
            theme.colors.playlistBackground = "#FFFFFF"
            theme.colors.playlistText = "#24292F"
            theme.colors.accent = "#0A74E6"
            theme.colors.titleBar = "#EDEFF3"
            theme.colors.titleBarText = "#1F2328"
        case "classic":
            theme.displayName = "Classic"
            theme.colors.background = "#000000"
            theme.colors.control = "#1E1E1E"
            theme.colors.playlistBackground = "#292929"
            theme.colors.accent = "#FAE100"
            theme.colors.titleBar = "#1E1E1E"
        default:
            theme.displayName = "Default Dark"
        }
        theme.source = .builtIn
        return theme
    }
}

// MARK: - Skin archive helper

/// A classic skin (.dsf) is a ZIP archive. We shell out to the system unzip
/// tool first (no third-party dependency, mirrors what Finder does) and fall
/// back to ditto when available.
enum SkinArchive {
    static private(set) var lastExtractionTool = "unzip"

    static func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let magic = (try? handle.read(upToCount: 4)) ?? Data()
        return magic == Data([0x50, 0x4B, 0x03, 0x04]) || magic == Data([0x50, 0x4B, 0x05, 0x06])
    }

    static func extract(_ url: URL) throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("mpp-skin-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        if isZip(url), FileManager.default.isExecutableFile(atPath: "/usr/bin/unzip") {
            if run("/usr/bin/unzip", ["-o", "-q", url.path, "-d", destination.path]) {
                lastExtractionTool = "unzip"
                return destination
            }
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/ditto") {
            if run("/usr/bin/ditto", ["-x", "-k", url.path, destination.path]) {
                lastExtractionTool = "ditto"
                return destination
            }
        }
        try? FileManager.default.removeItem(at: destination)
        throw ThemeError.archiveFailed("not a readable ZIP/.dsf skin")
    }

    private static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
