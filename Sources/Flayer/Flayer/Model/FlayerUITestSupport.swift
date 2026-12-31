import AppKit
import CryptoKit
import Foundation
import os

/// In-memory `UserDefaults` replacement used by headless snapshot renders (`--render-ui`) and render tests.
/// Every read and write stays in process memory so no `cfprefsd` domain or plist file is ever created.
final class FlayerInMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var storage: [String: Any] = [:]
    private nonisolated(unsafe) var registered: [String: Any] = [:]

    init() {
        super.init(suiteName: nil)!
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func reset() {
        withLock { storage.removeAll() }
    }

    var isEmpty: Bool {
        withLock { storage.isEmpty }
    }

    override func object(forKey defaultName: String) -> Any? {
        withLock { storage[defaultName] ?? registered[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        withLock {
            if let value { storage[defaultName] = value }
            else { storage.removeValue(forKey: defaultName) }
        }
    }

    override func removeObject(forKey defaultName: String) {
        withLock { _ = storage.removeValue(forKey: defaultName) }
    }

    override func string(forKey defaultName: String) -> String? {
        switch object(forKey: defaultName) {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return nil
        }
    }

    override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    override func integer(forKey defaultName: String) -> Int {
        switch object(forKey: defaultName) {
        case let value as Int: return value
        case let value as NSNumber: return value.intValue
        case let value as String: return Int(value) ?? 0
        default: return 0
        }
    }

    override func float(forKey defaultName: String) -> Float {
        switch object(forKey: defaultName) {
        case let value as Float: return value
        case let value as NSNumber: return value.floatValue
        case let value as String: return Float(value) ?? 0
        default: return 0
        }
    }

    override func double(forKey defaultName: String) -> Double {
        switch object(forKey: defaultName) {
        case let value as Double: return value
        case let value as NSNumber: return value.doubleValue
        case let value as String: return Double(value) ?? 0
        default: return 0
        }
    }

    override func bool(forKey defaultName: String) -> Bool {
        switch object(forKey: defaultName) {
        case let value as Bool: return value
        case let value as NSNumber: return value.boolValue
        case let value as String: return (value as NSString).boolValue
        default: return false
        }
    }

    override func url(forKey defaultName: String) -> URL? {
        if let value = object(forKey: defaultName) as? URL { return value }
        if let value = object(forKey: defaultName) as? String {
            return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        }
        if let value = object(forKey: defaultName) as? Data {
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: value) as URL?
        }
        return nil
    }

    override func set(_ value: Int, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) { set(url as Any?, forKey: defaultName) }

    override func register(defaults registrationDictionary: [String: Any]) {
        withLock {
            for (key, value) in registrationDictionary { registered[key] = value }
        }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        withLock { registered.merging(storage) { _, stored in stored } }
    }

    override func synchronize() -> Bool { true }
    override func removePersistentDomain(forName domainName: String) {}
    override func persistentDomain(forName domainName: String) -> [String: Any]? { nil }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {}
}

/// Explicit, opt-in data root for packaged GUI acceptance. Merely changing the
/// bundle identifier does not isolate the application's file-backed library.
enum FlayerUITestEnvironment {
    @TaskLocal static var renderRoot: URL? = nil
    /// In-memory defaults store injected by snapshot runs (`--render-ui`) and render tests so they never
    /// create a persistent `UserDefaults` domain or plist in `~/Library/Preferences`.
    @TaskLocal static var renderDefaults: FlayerInMemoryDefaults? = nil
    private static let launchRootPath = ProcessInfo.processInfo.environment["FLAYER_UI_TEST_ROOT"]
    private static let launchRoot: URL? = launchRootPath.flatMap { parent in
        guard parent.hasPrefix("/"), !parent.contains("\0") else { return nil }
        return try? prepareRoot(in: URL(fileURLWithPath: parent, isDirectory: true))
    }
    /// Set for the whole run of the `--render-ui` command-line process: work that runs outside the render task
    /// (SwiftUI-created tasks, main-queue callbacks, detached tasks) must still see the isolated root.
    private static let processWideRoot = OSAllocatedUnfairLock<URL?>(initialState: nil)
    private static let processWideDefaults = OSAllocatedUnfairLock<FlayerInMemoryDefaults?>(initialState: nil)
    static var requested: Bool { renderRoot != nil || processWideRoot.withLock { $0 } != nil || launchRootPath != nil }
    static var rootURL: URL? { renderRoot ?? processWideRoot.withLock { $0 } ?? launchRoot }
    static var activeInMemoryDefaults: FlayerInMemoryDefaults? { renderDefaults ?? processWideDefaults.withLock { $0 } }

    /// Makes `root` the data root of the whole process while `body` runs. A normal launch never calls this.
    static func withProcessWideRoot<T>(_ root: URL, _ body: () throws -> T) rethrows -> T {
        setProcessWideRoot(root)
        defer { setProcessWideRoot(nil) }
        return try body()
    }
    static func setProcessWideRoot(_ root: URL?) { processWideRoot.withLock { $0 = root } }

    /// Makes `defaults` the in-memory defaults store of the whole process while `body` runs (the command-line renderer only).
    static func withProcessWideDefaults<T>(_ defaults: FlayerInMemoryDefaults, _ body: () throws -> T) rethrows -> T {
        setProcessWideDefaults(defaults)
        defer { setProcessWideDefaults(nil) }
        return try body()
    }
    static func setProcessWideDefaults(_ defaults: FlayerInMemoryDefaults?) { processWideDefaults.withLock { $0 = defaults } }

    static func validatedRoot(in parent: URL) throws -> URL {
        let root = parent.standardizedFileURL.appendingPathComponent("01 UI隔离数据", isDirectory: true)  // l10n-ignore
        let canonicalParent = parent.resolvingSymlinksInPath().standardizedFileURL
        let home = (FlayerIsolatedDefaults.accountHome ?? FileManager.default.homeDirectoryForCurrentUser)
            .resolvingSymlinksInPath().standardizedFileURL
        let forbidden = ["Library/Application Support/Flayer", "Library/Caches/Flayer"].map {
            home.appendingPathComponent($0, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let canonicalRoot = canonicalParent.appendingPathComponent(root.lastPathComponent, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard canonicalParent.path != "/", canonicalParent.path != home.path,
              !forbidden.contains(where: { canonicalRoot == $0 || canonicalRoot.hasPrefix($0 + "/") }) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return root
    }

    static func prepareRoot(in parent: URL) throws -> URL {
        let root = try validatedRoot(in: parent)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        return root
    }

    /// The name of the preferences domain that belongs to this isolated data root (nil without one).
    static var suiteName: String? { rootURL.map(suiteName(for:)) }
    static func suiteName(for root: URL) -> String {
        let key = SHA256.hash(data: Data(root.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "flayer.system.tests.ui." + key
    }
    static var defaults: UserDefaults? {
        if let active = activeInMemoryDefaults { return active }
        return suiteName.flatMap { UserDefaults(suiteName: $0) }
    }

    /// Called after the final write in the renderer or after shutdown in the packaged GUI.
    static func removeOwnDefaultsDomain() {
        guard let suiteName else { return }
        FlayerIsolatedDefaults.removeDomain(suiteName)
    }
}

/// What an isolated GUI-test launch was asked to show. Every switch is inert without `FLAYER_UI_TEST_ROOT`.
struct FlayerUITestOptions: Equatable, Sendable {
    enum Page: String, CaseIterable, Sendable { case home, recents, cinema, vod, drives, settings, detail }
    /// `FLAYER_UI_TEST_SEED=pages`: fill the window with the sample content of `FlayerUITestPageSeed`.
    var seedsPages = false
    /// `FLAYER_UI_TEST_PAGE`: the first page.
    var page: Page?
    /// `FLAYER_UI_TEST_LAUNCH=1`: play the launch moment, which isolated runs otherwise skip.
    var playsLaunch = false
    /// `FLAYER_UI_TEST_NOTICE=1`: the home page still asks about matching posters online, which the sample content otherwise answers.
    var asksAboutMatching = false

    static let current = (try? FlayerUITestOptions(environment: ProcessInfo.processInfo.environment)) ?? FlayerUITestOptions()

    init() {}

    /// Throws on a value this build does not know, so that a misspelt request cannot pass as the default window.
    init(environment: [String: String]) throws {
        guard environment["FLAYER_UI_TEST_ROOT"] != nil else { return }
        if let seed = environment["FLAYER_UI_TEST_SEED"], !seed.isEmpty {
            guard seed == "pages" else { throw CocoaError(.featureUnsupported) }
            seedsPages = true
        }
        if let raw = environment["FLAYER_UI_TEST_PAGE"], !raw.isEmpty {
            guard let value = Page(rawValue: raw) else { throw CocoaError(.featureUnsupported) }
            page = value
        }
        playsLaunch = environment["FLAYER_UI_TEST_LAUNCH"] == "1"
        asksAboutMatching = environment["FLAYER_UI_TEST_NOTICE"] == "1"
    }
}

/// Observation of real UI state, never a command execution backdoor (the one word it takes: `takeCommand`).
/// It is disabled without FLAYER_UI_STATE_FILE. No media name, path, credential,
/// pasted text, subtitle, OSD or error message is serialized.
@MainActor enum FlayerUITestSupport {
    private static weak var session: FlayerSession?
    private static var timer: Timer?
    private static var destination: URL? {
        guard let raw = ProcessInfo.processInfo.environment["FLAYER_UI_STATE_FILE"], raw.hasPrefix("/"), !raw.contains("\0") else { return nil }
        return URL(fileURLWithPath: raw).standardizedFileURL
    }
    private(set) static var lastCommandID: String?
    private(set) static var inputPurpose: String?
    private(set) static var settingsPane: String?
    private(set) static var lastPowerAction: String?
    private static var revision: UInt64 = 0
    private static var lastContents: Data?
    private static var firstWindowTimestampUnix: Double?

    static func start(session: FlayerSession) {
        guard destination != nil else { return }
        self.session = session
        timer?.invalidate()
        let observation = Timer(timeInterval: 0.2, repeats: true) { _ in MainActor.assumeIsolated { observe() } }
        RunLoop.main.add(observation, forMode: .common)
        RunLoop.main.add(observation, forMode: .modalPanel)
        timer = observation
        write()
    }
    /// On the way into the film and back nothing is written: writing takes a frame, and the way is what is being looked at.
    private static func observe() {
        takeCommand()
        if session?.ui.roomMove == nil { write() }
    }

    /// The orders an isolated run takes from outside, one word in a file `<state file>.command`: `leave` goes back from the film to the
    /// room, as the back button does; `cover` and `zoom` are 最大化并盖住菜单栏 and 缩放. Only with an isolated data root; the file is removed
    /// first and anything else in it is ignored.
    @discardableResult
    static func takeCommand() -> Bool {
        guard let session, let destination else { return false }
        return takeCommand(session: session, destination: destination, isIsolated: FlayerUITestEnvironment.rootURL != nil)
    }

    static func takeCommand(session: FlayerSession, destination: URL, isIsolated: Bool) -> Bool {
        guard isIsolated else { return false }
        let file = destination.appendingPathExtension("command")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
        try? FileManager.default.removeItem(at: file)
        switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "leave": session.leavePlayback()
        case "cover": session.onWindowCommand?(.maximizeCoveringMenuBar)
        case "zoom": session.onWindowCommand?(.toggleMaximize)
        default: return false
        }
        return true
    }

    static func stop() { timer?.invalidate(); timer = nil; session = nil }
    static func recordCommand(_ id: FlayerCommandID) { lastCommandID = id.rawValue; write() }
    static func recordInput(_ purpose: CommandInputPurpose?) { inputPurpose = purpose?.rawValue; write() }
    static func recordSettings(_ page: String) { settingsPane = page; write() }
    static func recordPower(_ action: FlayerSystemCommandService.TimedAction) { lastPowerAction = action.rawValue; write() }

    static func overlayName(_ overlay: FlayerOverlay) -> String {
        switch overlay {
        case .none: return "none"
        case .palette: return "palette"
        case .mediaSearch: return "mediaSearch"
        case .openURL: return "openURL"
        case .live: return "live"
        case .translate: return "translate"
        case .quickSearch(let scope): return "quickSearch." + scope.rawValue
        case .subtitleBrowser: return "subtitleBrowser"
        case .sceneBrowser(let source): return "sceneBrowser." + source.rawValue
        case .favorites: return "favorites"
        case .properties: return "properties"
        case .nasBrowser: return "nasBrowser"
        case .vodDetail: return "vodDetail"
        case .settings: return "settings"
        }
    }

    private static func filmFrame(in window: NSWindow?) -> [String: Double] {
        guard let canvas = window?.contentView as? FlayerCanvasView, let film = canvas.layers.film.first?.frame else { return [:] }
        return ["x": film.minX, "y": canvas.bounds.height - film.maxY, "width": film.width, "height": film.height]
    }

    private static func keysHost(in window: NSWindow?) -> String {
        guard let layers = (window?.contentView as? FlayerCanvasView)?.layers, let holder = window?.firstResponder as? NSView else { return "none" }
        if let pages = layers.pages, holder.isDescendant(of: pages) { return "pages" }
        return layers.film.last.map(holder.isDescendant(of:)) == true ? "player" : "other"
    }

    static func snapshot(_ session: FlayerSession) -> [String: Any] {
        let ui = session.ui
        let visible = NSApp.windows.filter(\.isVisible)
        // The settings are a page of the main window.
        let settingsVisible = session.window?.isVisible == true && session.settingsOnScreen
        let options = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(ui.options))) ?? [:]
        let frame = session.window?.frame ?? .zero
        let phase: String
        switch session.model.phase {
        case .idle: phase = "idle"
        case .opening: phase = "opening"
        case .loading: phase = "loading"
        case .buffering: phase = "buffering"
        case .playing: phase = "playing"
        case .paused: phase = "paused"
        case .ended: phase = "ended"
        case .failed: phase = "failed"
        }
        return ["schemaVersion": 1, "isolatedDataRoot": FlayerUITestEnvironment.rootURL != nil,
            "overlay": overlayName(ui.overlay), "inspectorVisible": ui.inspectorVisible,
            "inspectorTab": ui.inspectorTab.rawValue, "miniMode": ui.isMiniMode, "desktopMode": ui.isDesktopMode,
            "fullscreen": ui.isFullscreen, "chromeVisible": ui.chromeVisible, "uiOptions": options,
            "sheetCount": NSApp.windows.filter { $0.sheetParent != nil }.count,
            "visibleWindowCount": visible.count, "mainWindowVisible": session.window?.isVisible ?? false,
            "mainWindowFrame": ["x": frame.origin.x, "y": frame.origin.y,
                                "width": frame.size.width, "height": frame.size.height],
            // Where the picture's view stands in the window, from its upper left corner; and which of the two hosts has the keys.
            "filmFrame": filmFrame(in: session.window), "mainWindowZoomed": session.window?.isZoomed ?? false, "keysHost": keysHost(in: session.window),
            "mainWindowAlpha": session.window?.alphaValue ?? 0,
            // The window number is what `screencapture -l` takes.
            "mainWindowNumber": session.window?.windowNumber ?? 0,
            "settingsWindowNumber": settingsVisible ? session.window?.windowNumber ?? 0 : 0,
            "seededPages": FlayerUITestOptions.current.seedsPages,
            // While the settings are open: the page behind them. `settingsVisible` says that they are.
            "homePage": "\(ui.navigation.pageBehindSettings)", "titlePageOpen": ui.navigation.route.titleKey != nil,
            "libraryTitleCount": session.home.model.model.allTitles.count,
            "mainWindowLevel": session.window?.level.rawValue ?? 0,
            "mainWindowMiniaturized": session.window?.isMiniaturized ?? false,
            "mainWindowKey": session.window?.isKeyWindow ?? false,
            "mainWindowMain": session.window?.isMainWindow ?? false,
            "applicationActive": NSApp.isActive,
            "resumePlayback": FlayerPreferencesStore.shared.value.resumePlayback,
            "interfaceTextSize": FlayerPreferencesStore.shared.value.interfaceTextSize.rawValue,
            "keyboardFocusActive": ui.keyboardFocus.isActive, "fullKeyboardAccess": NSApp.isFullKeyboardAccessEnabled,
            "homeReady": (session.window?.isVisible ?? false) && !session.hasMedia && !session.isOpening,
            "mainWindowOccluded": session.window.map { !$0.occlusionState.contains(.visible) } ?? true,
            "modalVisible": NSApp.modalWindow != nil, "settingsVisible": settingsVisible,
            "utilityPanels": FlayerUtilityWindows.visibleTestIdentifiers,
            "liveBrowserVisible": LiveBrowserWindowController.shared?.window?.isVisible ?? false,
            "settingsPane": settingsVisible ? (settingsPane ?? FlayerSettingsPane.general.rawValue) : "none",
            "dialogPurpose": inputPurpose ?? "none", "lastCommandID": lastCommandID ?? "none",
            "lastPowerAction": lastPowerAction ?? "none", "playbackPhase": phase,
            "engine": session.model.engine.rawValue, "hasMedia": session.model.media != nil,
            "mediaGeneration": session.controller.generation,
            "nativeRenderedFrames": session.controller.mpv?.renderer.metrics().renderedFrames ?? 0,
            "hardwareDecoding": session.model.media?.hardwareDecoding ?? false,
            "position": session.model.position, "duration": session.model.duration ?? 0,
            "playlistCount": session.controller.playlist.items.count,
            "playlistSelectionCount": ui.playlistSelection.count,
            "translationJobCount": session.model.translationJobs.count]
    }

    private static func write() {
        guard let destination, let session else { return }
        do {
            let state = snapshot(session)
            let comparable = try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
            guard comparable != lastContents else { return }
            revision &+= 1
            var output = state; output["revision"] = revision
            let now = Date()
            if firstWindowTimestampUnix == nil, session.window?.isVisible == true { firstWindowTimestampUnix = now.timeIntervalSince1970 }
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            output["timestampUTC"] = formatter.string(from: now)
            output["timestampUnix"] = now.timeIntervalSince1970
            output["firstWindowTimestampUnix"] = firstWindowTimestampUnix as Any? ?? NSNull()
            try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]).write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            lastContents = comparable
        } catch {
            // Observability must never change normal playback or expose paths.
        }
    }
}
