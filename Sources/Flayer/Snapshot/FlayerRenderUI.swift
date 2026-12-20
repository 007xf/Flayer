import AppKit
import SwiftUI

/// `Flayer --render-ui`: renders interface surfaces to PNG without showing a window. Each surface is built with
/// fixture state, hosted in a window that is never ordered front, laid out at a given size and captured at 2x.
/// Glass and blur cannot be captured offscreen, so views draw a flat stand-in (see `FlayerSnapshotContext`);
/// every picture has a JSON sidecar that lists its surface, appearance, flags, size and the stand-ins it used.
@MainActor
enum FlayerRenderUI {
    static let backingScale: CGFloat = 2

    nonisolated static func handles(_ arguments: [String]) -> Bool { arguments.contains("--render-ui") }

    /// Returns the process exit status: 0 on success, 64 for bad arguments, 1 when a picture could not be made.
    static func run(arguments: [String], processWide: Bool = false) -> Int32 {
        // The sample-text mode is set before anything is built (the surface list reads some texts when it is made) and put back afterwards.
        FlayerRenderSampleText.scoped(FlayerRenderOptions.sampleTextArgument(in: arguments)) { runInScope(arguments: arguments, processWide: processWide) }
    }

    private static func runInScope(arguments: [String], processWide: Bool) -> Int32 {
        // The command-line process also makes the language its launch language (process-wide, so work on any thread agrees). That has to
        // happen before anything asks for a text: building the surface list already does. The test runner must not: it takes the
        // task-local override below only.
        if processWide, let language = FlayerRenderOptions.languageArgument(in: arguments), !FlayerL10n.setLaunchOverride(language) {
            FileHandle.standardError.write(Data("Flayer --render-ui: the language was already decided for this process\n".utf8))
            return 1
        }
        let names = FlayerRenderSurfaces.all.map(\.name)
        let options: FlayerRenderOptions
        do { options = try FlayerRenderOptions.parse(Array(arguments.dropFirst()), knownSurfaces: names) }
        catch {
            FileHandle.standardError.write(Data("Flayer --render-ui: \(error)\n\(FlayerRenderOptions.usage)\n".utf8))
            return 64
        }
        if options.list {
            print(FlayerRenderSurfaces.all.map { "\($0.name)\t\($0.group)" }.joined(separator: "\n"))
            return 0
        }
        guard let out = options.out else { return 64 }
        guard let language = options.language else { return renderAll(options: options, names: names, out: out, processWide: processWide) }
        // The whole run is in that language, formatting locale included.
        return FlayerL10n.$override.withValue(language) { renderAll(options: options, names: names, out: out, processWide: processWide) }
    }

    private static func renderAll(options: FlayerRenderOptions, names: [String], out: URL, processWide: Bool) -> Int32 {
        let work = out.appendingPathComponent(".render-work", isDirectory: true)
        let root: URL
        do {
            _ = try FlayerUITestEnvironment.validatedRoot(in: work)
            try? FileManager.default.removeItem(at: work)
            root = try FlayerUITestEnvironment.prepareRoot(in: work)
        }
        catch { FileHandle.standardError.write(Data("Cannot create \(work.path): \(error.localizedDescription)\n".utf8)); return 1 }
        defer { try? FileManager.default.removeItem(at: work) }
        // The task-local scope covers the in-process test runner. The command-line process also makes the root and the
        // preferences store process-wide, so work outside the task (SwiftUI tasks, main-queue callbacks) cannot reach
        // the real Application Support or Caches.
        return FlayerUITestEnvironment.$renderRoot.withValue(root) {
            let defaults = FlayerInMemoryDefaults()
            return FlayerUITestEnvironment.$renderDefaults.withValue(defaults) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                return FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    guard processWide else { return renderAll(options: options, names: names, out: out, work: work) }
                    return FlayerUITestEnvironment.withProcessWideRoot(root) {
                        FlayerUITestEnvironment.withProcessWideDefaults(defaults) {
                            FlayerPreferencesStore.withProcessWideStore(preferences) {
                                renderAll(options: options, names: names, out: out, work: work)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func renderAll(options: FlayerRenderOptions, names: [String], out: URL, work: URL) -> Int32 {
        FlayerSnapshotMode.isActive = true
        // Interface options and command defaults stay in the injected `FlayerInMemoryDefaults` for this run,
        // so no persistent `UserDefaults` domain or plist file is created.
        defer { FlayerSnapshotMode.isActive = false; FlayerAccessibility.overrides = .none }
        FlayerAccessibility.overrides = options.accessibilityOverride
        // No Dock icon, no menu bar, no focus: the process never becomes a visible application.
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        // Values that views read from the real preferences domain come from an isolated argument domain instead.
        let defaults = UserDefaults.standard
        let originalArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(originalArguments, forName: UserDefaults.argumentDomain)
        }
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(["flayer.palette.recent": "", "flayer.translate.engine": "apple", "flayer.translate.target": "zh-Hans",
                                                 "flayer.translate.deeplxEndpoint": ""], forName: UserDefaults.argumentDomain)

        let fixture: FlayerRenderFixture
        do { fixture = try FlayerRenderFixture(work: work) }
        catch { FileHandle.standardError.write(Data("Cannot create the fixture: \(error.localizedDescription)\n".utf8)); return 1 }
        fixture.fillLibrary()
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        var failures = 0
        var index: [[String: Any]] = []
        for name in options.selectedNames(from: names) {
            guard let surface = FlayerRenderSurfaces.all.first(where: { $0.name == name }) else { continue }
            let frames: [FlayerRenderImages.Frame?] = surface.overVideo ? FlayerRenderImages.Frame.allCases.filter { $0 != .white }.map { Optional($0) } : [surface.fixedFrame]
            for frame in frames {
                for appearance in options.appearances {
                    var surfaceOptions = options
                    if surface.forcesIncreaseContrast { surfaceOptions.increaseContrast = true }
                    FlayerAccessibility.overrides = surfaceOptions.accessibilityOverride
                    let env = FlayerRenderEnv(fixture: fixture, options: surfaceOptions, appearance: appearance, frame: frame,
                                              size: options.size.flatMap { surface.usesWindowSize ? $0 : nil } ?? surface.size)
                    do {
                        // The run is one long call on the main thread, so nothing else drains its pool: without this every window, view
                        // graph and bitmap stays until the process ends, and a run of a few hundred pictures slows down and then crashes.
                        let entry = try autoreleasepool { try render(surface, env: env, out: out) }
                        index.append(entry)
                    } catch {
                        failures += 1
                        FileHandle.standardError.write(Data("FAILED \(name) (\(appearance.rawValue)): \(error)\n".utf8))
                    }
                }
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["pictures": index], options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: out.appendingPathComponent("index.json"))
        }
        // The fixture data root is scratch: nothing in it is worth keeping.
        _ = fixture
        fixture.library.close()
        print("Rendered \(index.count) pictures to \(out.path)" + (failures > 0 ? " (\(failures) failed)" : ""))
        return failures > 0 ? 1 : 0
    }

    // MARK: One picture

    struct RenderError: Error, CustomStringConvertible {
        let description: String
    }

    static func fileName(_ surface: FlayerRenderSurface, _ env: FlayerRenderEnv) -> String {
        var name = surface.name
        if let frame = env.frame, surface.fixedFrame == nil { name += "--\(frame.rawValue)-frame" }
        name += "--" + env.appearance.rawValue
        for flag in env.options.accessibilityFlags { name += "--" + flag }
        if let language = env.options.language { name += "--" + language.rawValue }
        return name
    }

    private static func render(_ surface: FlayerRenderSurface, env: FlayerRenderEnv, out: URL) throws -> [String: Any] {
        guard let language = surface.language, env.options.language == nil else { return try renderPicture(surface, env: env, out: out) }
        return try FlayerL10n.$override.withValue(language) { try renderPicture(surface, env: env, out: out) }
    }

    private static func renderPicture(_ surface: FlayerRenderSurface, env: FlayerRenderEnv, out: URL) throws -> [String: Any] {
        FlayerSnapshotRecorder.reset()
        env.fixture.reset()
        let built = try surface.build(env)
        // After the build: a surface's fixture resets the preferences to the standard size.
        if let size = env.options.textSize { FlayerPreferencesStore.shared.value.interfaceTextSize = size }
        var size = built.size ?? env.size
        if let height = env.options.height { size.height = height }
        // Increase Contrast is a system appearance variant: surface colours resolve to their high-contrast values.
        let highContrast = env.options.increaseContrast
        let appearanceName: NSAppearance.Name = env.appearance == .dark
            ? (highContrast ? .accessibilityHighContrastDarkAqua : .darkAqua)
            : (highContrast ? .accessibilityHighContrastAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: built.titled ? [.titled, .closable, .resizable, .fullSizeContentView] : [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearanceName)
        if built.titled {
            window.titlebarAppearsTransparent = true
            window.title = built.title ?? surface.name
            if built.hidesTitle { window.titleVisibility = .hidden }
        }
        built.configureWindow?(window)
        let locked = window.appearance?.name != appearanceName
        window.contentView = built.view
        window.setContentSize(size)
        built.view.frame = NSRect(origin: .zero, size: size)
        // Key without being shown, so that controls draw as they do in the front window.
        if built.titled { window.makeKey() }
        settle(window)
        if let prepare = built.prepareCapture {
            prepare(window)
            settle(window)
        }
        let target: NSView = built.titled ? (window.contentView?.superview ?? built.view) : built.view
        guard let rep = stableCapture(window, target) else { throw RenderError(description: "bitmap capture failed") }
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RenderError(description: "PNG encoding failed") }
        let base = fileName(surface, env)
        try png.write(to: out.appendingPathComponent(base + ".png"))
        var flags = env.options.accessibilityFlags
        if env.options.legacyMaterials { flags.append("legacy-materials") }
        var notes = built.notes
        if let collect = built.collectNotes { notes.append(contentsOf: collect(window)) }
        var sidecar: [String: Any] = [
            "surface": surface.name, "group": surface.group, "appearance": env.appearance.rawValue,
            "windowAppearance": (window.appearance?.name.rawValue ?? "system"), "appearanceLockedByTheWindow": locked,
            "frame": env.frame?.rawValue ?? NSNull(), "flags": flags, "language": env.options.language?.rawValue ?? NSNull(),
            "textSize": env.options.textSize?.rawValue ?? FlayerPreferencesStore.shared.value.interfaceTextSize.rawValue,
            "size": ["width": Int(target.bounds.width), "height": Int(target.bounds.height), "scale": Int(backingScale),
                     "pixelsWide": rep.pixelsWide, "pixelsHigh": rep.pixelsHigh],
            "standIns": FlayerSnapshotRecorder.used() + built.standIns,
            "notes": notes, "file": base + ".png",
        ]
        // Only the latin mode adds its key, so that a run in the default mode writes the same JSON as before the option existed.
        if env.options.sampleText == .latin { sidecar["sampleText"] = env.options.sampleText.rawValue }
        try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent(base + ".json"))
        window.contentView = nil
        window.close()
        return sidecar
    }

    /// Lets SwiftUI lay out, run `.task` and `.onAppear`, and finish the animations that start on appearance.
    static func settle(_ window: NSWindow) {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// Captures until two pictures in a row are identical (at most `maxAttempts` rounds of 0.25 s). A fixed wait is not
    /// enough on a busy machine: poster thumbnails and other `.task` work finish late and the picture would show a
    /// half-loaded state. Surfaces that never stop changing (a spinner) end on the last capture after the limit.
    static func stableCapture(_ window: NSWindow, _ target: NSView, maxAttempts: Int = 16) -> NSBitmapImageRep? {
        var previous = capture(target, scale: backingScale)
        for _ in 0..<maxAttempts {
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let current = capture(target, scale: backingScale) else { return previous }
            if let previous, let a = previous.bitmapData, let b = current.bitmapData, previous.bytesPerRow == current.bytesPerRow,
               previous.pixelsHigh == current.pixelsHigh,
               memcmp(a, b, previous.bytesPerRow * previous.pixelsHigh) == 0 { return current }
            previous = current
        }
        return previous
    }

    static func capture(_ view: NSView, scale: CGFloat) -> NSBitmapImageRep? {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }
}

/// Everything a surface builder needs.
@MainActor
struct FlayerRenderEnv {
    let fixture: FlayerRenderFixture
    let options: FlayerRenderOptions
    let appearance: FlayerRenderOptions.Appearance
    let frame: FlayerRenderImages.Frame?
    let size: CGSize

    var session: FlayerSession { fixture.session }

    func snapshotContext(expandedControls: Bool = false, launchProgress: Double? = nil) -> FlayerSnapshotContext {
        var context = FlayerSnapshotContext(standInGlass: true, legacyMaterials: options.legacyMaterials,
                                            expandedControls: expandedControls, launchProgress: launchProgress)
        if case .properties = session.ui.overlay { context.propertiesFolder = FlayerRenderPath.media.path }
        return context
    }

    /// The environment every hosted view gets: the stand-ins and the accessibility switches the options ask for.
    func decorate<V: View>(_ view: V, expandedControls: Bool = false, launchProgress: Double? = nil) -> AnyView {
        AnyView(view
            .environment(\.flayerSnapshot, snapshotContext(expandedControls: expandedControls, launchProgress: launchProgress))
            .environment(\.flayerAccessibility, options.accessibilityOverride)
            .environment(\.locale, options.language == nil ? Locale.current : FlayerL10n.locale))
    }

    func host<V: View>(_ view: V, expandedControls: Bool = false, launchProgress: Double? = nil) -> NSHostingView<AnyView> {
        let hosting = NSHostingView(rootView: decorate(view.flayerHostedRoot(), expandedControls: expandedControls, launchProgress: launchProgress))
        hosting.sizingOptions = []
        return hosting
    }
}

/// What a surface builder returns.
@MainActor
struct FlayerRenderBuilt {
    var view: NSView
    /// nil: the requested window size.
    var size: CGSize?
    /// Capture the window frame (title bar included), not just the content.
    var titled = false
    var title: String?
    /// The real window hides its title (it draws its own, or its toolbar sits in the title bar), so the harness window must too.
    var hidesTitle = false
    /// Applies what the real window does to itself (a forced appearance, its background); the sidecar says so.
    var configureWindow: ((NSWindow) -> Void)?
    var standIns: [String] = []
    var notes: [String] = []
    /// Optional hook run after the first settle pass and before capture (e.g., scrolling a grouped form to a target offset).
    var prepareCapture: ((NSWindow) -> Void)?
    /// Optional hook run after capture to record measured layout facts (such as pinned button frames) into the JSON sidecar notes.
    var collectNotes: ((NSWindow) -> [String])?
}

/// One photographable surface.
struct FlayerRenderSurface {
    let name: String
    let group: String
    var size = CGSize(width: 1180, height: 720)
    /// `--size` applies (window surfaces); dialogs and panels keep their own size.
    var usesWindowSize = false
    /// Drawn over the two fixture video frames.
    var overVideo = false
    /// One fixed picture behind the surface (the white frame of the reading-panel surfaces); it does not add to the file name.
    var fixedFrame: FlayerRenderImages.Frame?
    /// The surface is photographed with Increase Contrast whatever the run asks for (its picture name says so, as `--increase-contrast` does).
    var forcesIncreaseContrast = false
    /// The surface is photographed in this language when the run does not choose one (its picture name does not change).
    var language: FlayerL10n.Language?
    let build: @MainActor (FlayerRenderEnv) throws -> FlayerRenderBuilt
}
