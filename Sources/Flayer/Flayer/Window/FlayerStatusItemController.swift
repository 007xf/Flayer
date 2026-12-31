import AppKit
import Darwin

/// One status item in the system menu bar. The protocol keeps the AppKit status bar out of the tests.
@MainActor
protocol FlayerStatusItemHandle: AnyObject {
    func configure(image: NSImage, label: String, menu: NSMenu)
    func setAccessibilityValue(_ value: String?)
    /// Called when the system hides the item without Flayer asking (the person drags it out of the menu bar or hides it in System
    /// Settings). Cleared by `remove()`.
    var onHidden: (@MainActor () -> Void)? { get set }
    func remove()
}

@MainActor
protocol FlayerStatusBarProviding {
    func addItem() -> FlayerStatusItemHandle
}

/// The real status bar.
@MainActor
struct FlayerSystemStatusBar: FlayerStatusBarProviding {
    private final class Handle: FlayerStatusItemHandle {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        var onHidden: (@MainActor () -> Void)?
        private var visibility: NSKeyValueObservation?
        func configure(image: NSImage, label: String, menu: NSMenu) {
            item.autosaveName = "FlayerStatusItem"   // keeps the position the user dragged it to
            // The system remembers a hidden item under its autosave name: turning the switch on again is an explicit wish to see it.
            item.isVisible = true
            item.button?.image = image
            item.button?.imagePosition = .imageOnly
            item.button?.setAccessibilityLabel(label)
            item.menu = menu
            visibility = item.observe(\.isVisible, options: [.new]) { [weak self] item, _ in
                guard !item.isVisible else { return }
                Task { @MainActor [weak self] in self?.onHidden?() }
            }
        }
        func setAccessibilityValue(_ value: String?) { item.button?.setAccessibilityValue(value) }
        func remove() {
            visibility?.invalidate(); visibility = nil; onHidden = nil
            NSStatusBar.system.removeStatusItem(item)
        }
    }
    func addItem() -> FlayerStatusItemHandle { Handle() }
}

/// A window that can be brought forward; NSWindow is one. Lets a test see the order of the calls without a real window.
@MainActor
protocol FlayerRaisableWindow: AnyObject {
    var isMiniaturized: Bool { get }
    func deminiaturize(_ sender: Any?)
    func makeKeyAndOrderFront(_ sender: Any?)
}

extension NSWindow: FlayerRaisableWindow {}

enum FlayerWindowRaise {
    /// A window minimised to the Dock comes back first (ordering it front alone leaves it there), then it becomes the key window.
    @MainActor static func raise(_ window: FlayerRaisableWindow?) {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}

/// What the menu rows do. The live set goes through the session; tests inject their own so no panel opens.
struct FlayerStatusItemActions {
    var togglePlay: @MainActor () -> Void
    var command: @MainActor (String) -> Void
    var open: @MainActor (URL) -> Void
    var openFile: @MainActor () -> Void
    var openURL: @MainActor () -> Void
    var nasBrowser: @MainActor () -> Void
    var settings: @MainActor () -> Void

    @MainActor static func live(session: FlayerSession) -> FlayerStatusItemActions {
        .init(togglePlay: { if session.ui.roomMove != .leaving { session.togglePlay() } },
              command: { session.perform(.init(rawValue: $0)) },
              open: { session.open(.init(source: .url($0))) },
              openFile: { session.presentOpenPanel() },
              openURL: { session.presentURL() },
              nasBrowser: { session.presentDriveBrowser() },
              settings: { session.onShowSettings?(nil) })
    }
}

/// Which recent items are still there, without touching a volume that cannot answer.
enum FlayerRecentFiles {
    struct Volume: Equatable {
        var root: String
        var isLocal: Bool
    }

    /// The mounted volumes read from the kernel mount table without blocking on stale network shares (`getfsstat` with `MNT_NOWAIT`).
    static func mountedVolumes() -> [Volume] {
        let count = Int(getfsstat(nil, 0, MNT_NOWAIT))
        guard count > 0 else { return [] }
        // Leave headroom in case a volume mounts between the count query and the fill call.
        var mounts = Array(repeating: statfs(), count: count + 8)
        let written = mounts.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return getfsstat(base, Int32(buffer.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        }
        guard written > 0 else { return [] }
        return volumes(from: Array(mounts.prefix(Int(written))))
    }

    /// Converts kernel `statfs` records into volume entries using `MNT_LOCAL` and `f_mntonname`.
    static func volumes(from mounts: [statfs]) -> [Volume] {
        mounts.compactMap { mount in
            let raw = withUnsafePointer(to: mount.f_mntonname) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard !raw.isEmpty else { return nil }
            let root = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            return Volume(root: root, isLocal: (mount.f_flags & UInt32(MNT_LOCAL)) != 0)
        }
    }

    /// Addresses that are not files are kept. A file under `/Volumes` whose volume is not mounted is dropped without asking the file
    /// system, and a file on a network volume is kept without a stat (a stat on a dead mount can block the menu for a long time).
    /// Everything else is checked with `exists`.
    static func isAvailable(_ url: URL, volumes: [Volume], exists: (URL) -> Bool) -> Bool {
        guard url.isFileURL else { return true }
        let path = url.path
        let owner = volumes.filter { $0.root != "/" && (path == $0.root || path.hasPrefix($0.root + "/")) }
            .max { $0.root.count < $1.root.count }
        if let owner { return owner.isLocal ? exists(url) : true }
        if path.hasPrefix("/Volumes/") { return false }
        return exists(url)
    }

    /// The title of a recent row: the library's title, else the file name, else the host only, else a localized placeholder (never blank, never a whole address or query string).
    static func title(url: URL, libraryTitle: String) -> String {
        let trimmed = FlayerDisplayText.sanitized(libraryTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let name = FlayerDisplayText.sanitized(url.lastPathComponent).trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != "/" { return name }
        if let host = url.host.map({ FlayerDisplayText.sanitized($0).trimmingCharacters(in: .whitespacesAndNewlines) }), !host.isEmpty {
            return host
        }
        return FlayerDisplayText.untitledPlaceholder
    }
}

enum FlayerStatusItemPolicy {
    /// The item is made only by the running application: never in an offscreen snapshot run (`--render-ui`) and never in an
    /// isolated GUI test run.
    static func isAllowed(isUITest: Bool, isSnapshot: Bool) -> Bool { !isUITest && !isSnapshot }

    static func isAllowedHere() -> Bool {
        isAllowed(isUITest: FlayerUITestEnvironment.requested, isSnapshot: FlayerRenderUI.handles(ProcessInfo.processInfo.arguments))
    }
}

/// Owns the status item: adds it while 在菜单栏中显示 Flayer is on, removes it when the switch goes off, and builds the menu from the
/// current state each time it opens. It never changes how long the application runs: the activation policy stays regular and
/// `applicationShouldTerminateAfterLastWindowClosed` stays as it is.
@MainActor
final class FlayerStatusItemController: NSObject, NSMenuDelegate {
    private let session: FlayerSession
    private let preferences: FlayerPreferencesStore
    private let statusBar: FlayerStatusBarProviding
    private let allowed: Bool
    private let bringForward: () -> Void
    private let activate: () -> Void
    private let terminate: () -> Void
    private let fileExists: (URL) -> Bool
    private let volumes: () -> [FlayerRecentFiles.Volume]
    private let actions: FlayerStatusItemActions
    private var handle: FlayerStatusItemHandle?
    private var menu: NSMenu?
    private var observation: Task<Void, Never>?
    private var clock: Timer?
    private weak var positionItem: NSMenuItem?

    var isInstalled: Bool { handle != nil }
    /// Whether the once-a-second refresh of the position line is running (only while an open menu has such a line).
    var isClockRunning: Bool { clock != nil }

    init(session: FlayerSession, preferences: FlayerPreferencesStore? = nil,
         statusBar: FlayerStatusBarProviding? = nil, allowed: Bool? = nil,
         bringForward: (() -> Void)? = nil, activate: (() -> Void)? = nil, terminate: (() -> Void)? = nil,
         fileExists: ((URL) -> Bool)? = nil, volumes: (() -> [FlayerRecentFiles.Volume])? = nil,
         actions: FlayerStatusItemActions? = nil) {
        self.session = session
        self.preferences = preferences ?? .shared
        self.statusBar = statusBar ?? FlayerSystemStatusBar()
        self.allowed = allowed ?? FlayerStatusItemPolicy.isAllowedHere()
        // The application passes its own `showMainWindow()`; this default is the same steps for a bare controller: a window
        // minimised to the Dock comes back, then Flayer is activated, so a panel opened from the menu is not behind other apps.
        self.bringForward = bringForward ?? { [weak session] in
            FlayerWindowRaise.raise(session?.window)
            NSApp.activate(ignoringOtherApps: true)
        }
        self.activate = activate ?? { NSApp.activate(ignoringOtherApps: true) }
        self.terminate = terminate ?? { NSApp.terminate(nil) }
        self.fileExists = fileExists ?? { FileManager.default.fileExists(atPath: $0.path) }
        self.volumes = volumes ?? { FlayerRecentFiles.mountedVolumes() }
        self.actions = actions ?? .live(session: session)
        super.init()
    }

    /// Applies the switch now and follows it (and the playback state read by the accessibility value) from here on.
    /// `stop()` ends the loop; the task holds the controller only for the moment of each `apply()`, never while it waits.
    func start() {
        guard observation == nil else { return }
        apply()
        let preferences = self.preferences, session = self.session
        observation = Task { [weak self] in
            // The task starts a turn after `start()`: a change made in between is read here, since tracking only sees later ones.
            self?.apply()
            while !Task.isCancelled {
                await FlayerObservation.nextChange {
                    _ = preferences.value.showMenuBarItem
                    _ = session.model.media
                    _ = session.model.phase
                    _ = session.isPlaying   // what the accessibility value derives from (it reads more than the phase)
                }
                guard !Task.isCancelled, let self else { return }
                self.apply()
            }
        }
    }

    func stop() {
        observation?.cancel(); observation = nil
        remove()
    }

    /// Adds or removes the item to match the switch; refreshes the accessibility value.
    func apply() {
        guard allowed, preferences.value.showMenuBarItem else { remove(); return }
        if handle == nil {
            let menu = NSMenu(title: "Flayer")
            menu.autoenablesItems = false
            menu.delegate = self
            let item = statusBar.addItem()
            item.configure(image: FlayerMenuBarGlyph.image(), label: "Flayer", menu: menu)
            // Removed through the system: the switch follows, so it never says on while nothing is shown.
            item.onHidden = { [weak self] in self?.itemWasHiddenBySystem() }
            handle = item
            self.menu = menu
        }
        handle?.setAccessibilityValue(FlayerStatusMenuModel.accessibilityValue(media: currentMedia, isPlaying: session.isPlaying))
    }

    private func itemWasHiddenBySystem() {
        guard handle != nil else { return }
        preferences.value.showMenuBarItem = false
        apply()
    }

    private func remove() {
        stopClock()
        handle?.remove()
        handle = nil
        menu = nil
    }

    // MARK: Model input

    private var currentMedia: FlayerStatusMenuModel.Media? {
        guard session.hasMedia, let media = session.model.media else { return nil }
        return .init(title: media.title, isLive: media.isLive, position: session.model.position, duration: session.model.duration)
    }

    /// The state the menu is built from. The library is read only while history is on.
    func menuInput() -> FlayerStatusMenuModel.Input {
        let records = preferences.value.persistHistory
        var input = FlayerStatusMenuModel.Input(media: currentMedia, isPlaying: session.isPlaying, recordsHistory: records)
        if input.media != nil {
            input.previousEnabled = session.controller.state(of: .init(rawValue: FlayerStatusMenuModel.previousCommand)).isEnabled
            input.nextEnabled = session.controller.state(of: .init(rawValue: FlayerStatusMenuModel.nextCommand)).isEnabled
        }
        if records {
            // Read in growing pages until five usable items are found or the list ends. A file on an unmounted volume is dropped
            // without a stat and a file on a network volume is not stat'ed (see `FlayerRecentFiles`).
            let mounted = volumes()
            var limit = 25, seen = 0
            collect: while input.recents.count < FlayerStatusMenuModel.maximumRecents {
                let rows = session.controller.library.recent(limit: limit)
                for row in rows.dropFirst(seen) where FlayerRecentFiles.isAvailable(row.url, volumes: mounted, exists: fileExists) {
                    input.recents.append(.init(url: row.url, title: FlayerRecentFiles.title(url: row.url, libraryTitle: row.title)))
                    if input.recents.count == FlayerStatusMenuModel.maximumRecents { break collect }
                }
                seen = rows.count
                if rows.count < limit || limit >= 400 { break }
                limit *= 2
            }
        }
        return input
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if positionItem != nil { startClock() }
    }

    func menuDidClose(_ menu: NSMenu) {
        stopClock()
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        positionItem = nil
        for entry in FlayerStatusMenuModel.make(menuInput()).entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .row(let row):
                menu.addItem(menuItem(for: row))
            }
        }
    }

    private final class Box: NSObject {
        let action: FlayerStatusMenuModel.Action
        init(_ action: FlayerStatusMenuModel.Action) { self.action = action }
    }

    private func menuItem(for row: FlayerStatusMenuModel.Row) -> NSMenuItem {
        if row.kind == .recentHeader { return NSMenuItem.sectionHeader(title: row.title) }
        let item = NSMenuItem(title: row.title, action: row.action == nil ? nil : #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.isEnabled = row.isEnabled
        item.subtitle = row.subtitle
        if let action = row.action { item.representedObject = Box(action) }
        if row.kind == .nowPlaying { positionItem = item }
        return item
    }

    // The position line keeps counting while the menu is open (a timer in the common run-loop modes runs during menu tracking).
    private func startClock() {
        stopClock()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPosition() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private func stopClock() { clock?.invalidate(); clock = nil }

    func refreshPosition() {
        guard let item = positionItem, let media = currentMedia else { return }
        item.subtitle = FlayerStatusMenuModel.detail(media)
    }

    // MARK: Actions

    @objc private func choose(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? Box)?.action else { return }
        perform(action)
    }

    func perform(_ action: FlayerStatusMenuModel.Action) {
        switch action {
        case .togglePlay: actions.togglePlay()
        case .command(let id): actions.command(id)
        case .openRecent(let url): bringForward(); actions.open(url)
        case .openFile: bringForward(); actions.openFile()
        case .openURL: bringForward(); actions.openURL()
        case .nasBrowser: bringForward(); actions.nasBrowser()
        case .showWindow: bringForward()
        case .settings: bringForward(); actions.settings()
        case .quit:
            // Quitting while something plays asks first (AppDelegate.applicationShouldTerminate): Flayer is usually not the active
            // app here, so it comes forward or the question would sit behind other windows.
            if preferences.value.confirmQuitWhilePlaying, session.isPlaybackRunning { activate() }
            terminate()
        }
    }
}
