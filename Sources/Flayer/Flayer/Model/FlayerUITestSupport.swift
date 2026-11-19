import AppKit
import CryptoKit
import Foundation

/// Explicit, opt-in data root for packaged GUI acceptance. Merely changing the
/// bundle identifier does not isolate the application's file-backed library.
enum FlayerUITestEnvironment {
    static let requested = ProcessInfo.processInfo.environment["FLAYER_UI_TEST_ROOT"] != nil
    static let rootURL: URL? = {
        guard let raw = ProcessInfo.processInfo.environment["FLAYER_UI_TEST_ROOT"], raw.hasPrefix("/"),
              !raw.contains("\0") else { return nil }
        let parent = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        guard parent.path != "/", parent.path != NSHomeDirectory() else { return nil }
        let root = parent.appendingPathComponent("01 UI隔离数据", isDirectory: true)  // l10n-ignore
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { return nil }
            return root
        } catch { return nil }
    }()
    /// The name of the preferences domain that belongs to this isolated data root (nil without one).
    static let suiteName: String? = {
        guard let rootURL else { return nil }
        let key = SHA256.hash(data: Data(rootURL.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "flayer.system.tests.ui." + key
    }()
    static let defaults: UserDefaults? = suiteName.flatMap { UserDefaults(suiteName: $0) }

    /// Removes this root's own preferences domain, and no other, together with the empty file the system leaves for it. The
    /// renderer calls it when a run ends: it set the root itself and the root is scratch, so the domain that mirrors it must
    /// not outlive it. Only the one file named after this suite is touched.
    static func removeOwnDefaultsDomain() {
        guard let suiteName else { return }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.synchronize()  // flush the removal so that the file is final before it is deleted
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let file = library.appendingPathComponent("Preferences", isDirectory: true).appendingPathComponent(suiteName + ".plist")
        try? FileManager.default.removeItem(at: file)
    }
}

/// Read-only observation of real UI state, never a command execution backdoor.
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
        let observation = Timer(timeInterval: 0.2, repeats: true) { _ in MainActor.assumeIsolated { write() } }
        RunLoop.main.add(observation, forMode: .common)
        RunLoop.main.add(observation, forMode: .modalPanel)
        timer = observation
        write()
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
        case .openURL: return "openURL"
        case .live: return "live"
        case .translate: return "translate"
        case .quickSearch(let scope): return "quickSearch." + scope.rawValue
        case .subtitleBrowser: return "subtitleBrowser"
        case .sceneBrowser(let source): return "sceneBrowser." + source.rawValue
        case .favorites: return "favorites"
        case .properties: return "properties"
        case .nasBrowser: return "nasBrowser"
        }
    }

    static func snapshot(_ session: FlayerSession) -> [String: Any] {
        let ui = session.ui
        let visible = NSApp.windows.filter(\.isVisible)
        let settingsVisible = visible.contains { $0.windowController is FlayerSettingsWindowController }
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
            "mainWindowAlpha": session.window?.alphaValue ?? 0,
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
