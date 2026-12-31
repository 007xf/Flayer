import AppKit
import Observation

/// Records the next chord for one command in the key settings, or the global boss key's chord. The recording monitor belongs to the settings window: an event of
/// another window (the player) is never recorded or swallowed, the monitor goes when the pane disappears, when the window stops being
/// key, closes or starts a sheet, when text editing begins in it, and it is never installed twice. It never starts over a sheet, over
/// input-method composition or over a field editor that will not resign. The monitor, the notifications and the key window are
/// injected, so tests need no window server. Starting and ending a recording is shared (`arm`, `disarm`): the boss key is the second
/// recording target and has its own `handle` branch. While any recording runs the registered boss key is paused (`GlobalHotKeys`), so
/// that pressing its own chord reaches the recorder instead of hiding the app.
@MainActor
@Observable
final class FlayerKeyRecorder {
    /// What the last recording did, shown under the command's row.
    struct Result: Equatable {
        var command: FlayerCommandID
        var chord: FlayerKeyChord
        /// Commands that lost the chord to this one.
        var removedFrom: [FlayerCommandID] = []
        var overlapsKeyboardNavigation = false
        var replacedBuiltIn: FlayerBuiltInKey?
    }

    /// A built-in key was pressed once: the same key again confirms; Escape stops the recording; a different built-in key replaces the confirmation with its own, and a chord with no conflict is simply recorded.
    struct Confirmation: Equatable {
        var command: FlayerCommandID
        var chord: FlayerKeyChord
        var builtIn: FlayerBuiltInKey
    }

    struct Environment {
        var addMonitor: (@escaping (NSEvent) -> NSEvent?) -> Any?
        var removeMonitor: (Any) -> Void
        var center: NotificationCenter
        /// The window that is key at the moment of an event.
        var keyWindow: @MainActor () -> NSWindow? = { NSApp?.keyWindow }
        static let system = Environment(
            addMonitor: { handler in NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handler) },
            removeMonitor: { NSEvent.removeMonitor($0) }, center: .default)
    }

    /// What pauses and restores the system-wide boss key around a recording. Every pause is matched by one resume.
    struct GlobalHotKeys {
        var suspend: () -> Void = {}
        var resume: () -> Void = {}
        static let none = GlobalHotKeys()
    }

    private(set) var recording: FlayerCommandID?
    /// A boss-key chord is being recorded (never together with `recording`: there is one recorder and one monitor).
    private(set) var isRecordingBossKey = false
    /// Why the last press was refused, shown while the boss-key recording goes on.
    private(set) var bossKeyRejection: BossKeyRejection?
    private(set) var confirmation: Confirmation?
    private(set) var result: Result?
    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private let bindings: FlayerKeyBindings
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let builtInKeysOff: () -> Bool
    @ObservationIgnored private let globalHotKeys: GlobalHotKeys
    @ObservationIgnored private var onBossKey: ((VodBossShortcut) -> Void)?
    @ObservationIgnored private var onBossKeyReject: ((BossKeyRejection) -> Void)?

    /// Monitors installed and not yet removed (0 or 1).
    var installedMonitors: Int { monitor == nil ? 0 : 1 }

    init(bindings: FlayerKeyBindings, environment: Environment = .system, builtInKeysOff: @escaping () -> Bool = { false },
         globalHotKeys: GlobalHotKeys = .none) {
        self.bindings = bindings
        self.environment = environment
        self.builtInKeysOff = builtInKeysOff
        self.globalHotKeys = globalHotKeys
    }

    /// The window a recording may start in: not without one, not over a sheet, not over input-method composition (which would be
    /// cancelled), and not while a field editor holds the keyboard and will not give it up.
    private func startableWindow(_ window: NSWindow?) -> NSWindow? {
        guard let window, window.attachedSheet == nil, !FlayerInputOwnership.hasMarkedText(in: window) else { return nil }
        // Clicking the recorder in a Mac window does not necessarily move first responder from its search field.
        if FlayerInputOwnership.isEditing(in: window), !window.makeFirstResponder(nil) { return nil }
        return window
    }

    /// Starts recording for `command` in `window`. A recording that is already running ends first, so there is one monitor at most.
    func start(_ command: FlayerCommandID, in window: NSWindow?) {
        stop()
        guard let window = startableWindow(window) else { return }
        recording = command
        result = nil
        arm(in: window)
    }

    /// Starts recording the global boss key's chord; `commit` gets a chord that the back end would accept, after the monitor is gone.
    /// Same rules as `start`, and a recording of either kind that is already running ends first.
    /// `reject` gets every refusal of a key press (the pane announces it), whether or not the text on screen changes.
    func startBossKey(in window: NSWindow?, commit: @escaping (VodBossShortcut) -> Void, reject: ((BossKeyRejection) -> Void)? = nil) {
        stop()
        guard let window = startableWindow(window) else { return }
        isRecordingBossKey = true
        bossKeyRejection = nil
        result = nil
        onBossKey = commit
        onBossKeyReject = reject
        arm(in: window)
    }

    func stop() {
        recording = nil
        confirmation = nil
        isRecordingBossKey = false
        bossKeyRejection = nil
        onBossKey = nil
        onBossKeyReject = nil
        disarm()
    }

    /// The recorder that waits for a chord. The player window has a key monitor of its own, which must leave the keys of its window alone
    /// meanwhile, whichever of the two monitors is asked first.
    private(set) static weak var waiting: FlayerKeyRecorder?
    static func isWaiting(in window: NSWindow) -> Bool { waiting.map { $0.window === window } ?? false }

    /// Installs the one monitor and the observers that end the recording; the observers are scoped to `window`.
    private func arm(in window: NSWindow) {
        self.window = window
        Self.waiting = self
        monitor = environment.addMonitor { [weak self] event in
            guard let self else { return event }
            return self.handle(event, from: event.window, keyWindow: self.environment.keyWindow())
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willBeginSheetNotification] {
            observers.append(environment.center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            })
        }
        // Covers both NSTextView and AppKit's shared field editor; never observes or reads the text.
        for name in [NSText.didBeginEditingNotification, NSControl.textDidBeginEditingNotification] {
            observers.append(environment.center.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak window] note in
                MainActor.assumeIsolated {
                    guard let window, (note.object as? NSView)?.window === window else { return }
                    self?.stop()
                }
            })
        }
        // The registered boss key steps aside for every recording, a command's too: a chord equal to the boss key's would otherwise hide
        // the app at the moment it is pressed.
        globalHotKeys.suspend()
    }

    private func disarm() {
        guard let monitor else { return }
        environment.removeMonitor(monitor)
        self.monitor = nil
        if Self.waiting === self { Self.waiting = nil }
        for token in observers { environment.center.removeObserver(token) }
        observers = []
        globalHotKeys.resume()
    }

    deinit {
        // A recorder that goes while armed still brings the paused boss key back (the pairing of `arm` and `disarm`). Views drop their
        // state on the main thread; anywhere else the pause is left to the next refresh rather than touching the registry off-main.
        if monitor != nil, Thread.isMainThread { MainActor.assumeIsolated { globalHotKeys.resume() } }
        if let monitor { environment.removeMonitor(monitor) }
        for token in observers { environment.center.removeObserver(token) }
    }

    /// One key press while recording. nil consumes the event. An event that does not belong to the recorder's window, a sheet, or
    /// text editing in the window ends the recording and is returned untouched.
    func handle(_ event: NSEvent, from eventWindow: NSWindow?, keyWindow: NSWindow?) -> NSEvent? {
        guard recording != nil || isRecordingBossKey, let window else { return event }
        guard event.type == .keyDown else { return event }
        guard keyWindow === window, eventWindow === window, window.attachedSheet == nil, !FlayerInputOwnership.isEditing(in: window) else {
            stop()
            return event
        }
        // A repeat (the key that opened the recorder, or a held key) is not a fresh choice and never the confirming second press.
        guard !event.isARepeat else { return nil }
        if event.keyCode == 53 { stop(); return nil }
        if isRecordingBossKey { return handleBossKey(event) }
        guard let command = recording else { return event }
        // A key that cannot form a chord (a bare modifier, a dead key) is not the recorder's: it goes on to the window.
        guard let chord = FlayerKeyChord(event: event) else { return event }
        if !builtInKeysOff(), let builtIn = bindings.builtInConflict(for: chord) {
            if confirmation != Confirmation(command: command, chord: chord, builtIn: builtIn) {
                confirmation = Confirmation(command: command, chord: chord, builtIn: builtIn)
                return nil
            }
            commit(chord, to: command, replacing: builtIn)
            return nil
        }
        commit(chord, to: command, replacing: nil)
        return nil
    }

    /// Any key is swallowed while the boss key is recorded: a chord the back end accepts ends the recording, anything else is
    /// refused with its reason and the recording goes on.
    private func handleBossKey(_ event: NSEvent) -> NSEvent? {
        switch BossKeyRules.shortcut(keyCode: event.keyCode, flags: event.modifierFlags) {
        case .success(let shortcut):
            // The monitor goes and the boss key comes back before the preference changes, as for a command.
            let commit = onBossKey
            stop()
            commit?(shortcut)
        case .failure(let hint):
            let rejection = BossKeyRejection(hint: hint, pressed: FlayerKeyChord(event: event)?.display)
            bossKeyRejection = rejection
            onBossKeyReject?(rejection)
        }
        return nil
    }

    private func commit(_ chord: FlayerKeyChord, to command: FlayerCommandID, replacing builtIn: FlayerBuiltInKey?) {
        // The monitor and the observers go before the binding changes, so that the row redrawing from it finds no recording.
        stop()
        let others = bindings.conflicts(for: chord, excluding: command)
        bindings.bind(chord, to: command)
        result = Result(command: command, chord: chord, removedFrom: others, overlapsKeyboardNavigation: chord.overlapsKeyboardNavigation,
                        replacedBuiltIn: builtIn)
    }
}
