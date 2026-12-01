import AppKit

/// Asks the user before a flayer:// link or an address from the Services menu is opened. It is the confirmer the application
/// installs as `FlayerExternalOpenService.defaultConfirmer`, once at start-up and before the links that launched the app are
/// handed over. The service queues, so this shows one dialog at a time.
///
/// A link can launch the app before its window exists. The question is then held until the window is attached instead of being
/// dropped, and a task that is cancelled meanwhile answers cancel.
@MainActor
final class FlayerLinkConfirmer {
    typealias Decision = FlayerExternalOpenService.Decision
    typealias Request = FlayerExternalOpenService.PendingRequest
    /// Shows the question on `window` and returns the answer; nil when the dialog ended without one (its window closed).
    typealias Presenter = @MainActor (NSWindow?, Request) async -> Decision?

    private let presenter: Presenter
    private weak var window: NSWindow?
    private var hasWindow = false
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(presenter: @escaping Presenter = FlayerLinkConfirmer.presentDialog) {
        self.presenter = presenter
    }

    /// The number of questions that wait for the window.
    var waitingCount: Int { waiting.count }

    /// Installs this confirmer for every service that has none of its own. Returns it so that the caller can attach the window.
    @discardableResult
    static func install(presenter: @escaping Presenter = FlayerLinkConfirmer.presentDialog) -> FlayerLinkConfirmer {
        let confirmer = FlayerLinkConfirmer(presenter: presenter)
        FlayerExternalOpenService.defaultConfirmer = { await confirmer.confirm($0) }
        return confirmer
    }

    /// The player window exists: held questions are shown on it. Attaching again replaces the window.
    func attach(window: NSWindow?) {
        self.window = window
        hasWindow = true
        let held = waiting
        waiting = [:]
        for continuation in held.values { continuation.resume(returning: true) }
    }

    /// The answer to one question; `.cancel` for a dialog that ended any way other than a button, and for a cancelled task.
    func confirm(_ request: Request) async -> Decision {
        guard await windowIsReady() else { return .cancel }
        return await presenter(window, request) ?? .cancel
    }

    private func windowIsReady() async -> Bool {
        if hasWindow { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if hasWindow || Task.isCancelled { continuation.resume(returning: hasWindow); return }
                waiting[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiting.removeValue(forKey: id)?.resume(returning: false) }
        }
    }

    /// The real dialog: a sheet on the player window, or a centred panel when the window is not on screen.
    static func presentDialog(window: NSWindow?, request: Request) async -> Decision? {
        // Something from outside asked: the sheet or panel must be seen.
        NSApp.activate(ignoringOtherApps: true)
        return await run(window: window, request: request)
    }

    /// The dialog itself, without activating the application. `presented` receives the panel once it is on screen (tests close it).
    static func run(window: NSWindow?, request: Request, presented: ((NSPanel) -> Void)? = nil) async -> Decision? {
        await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth, presented: presented) { finish in
            FlayerExternalLinkDialog(request: request) { finish($0) }
        }
    }
}

/// The order every launch path of the application follows for outside links: the confirmer is installed first, the links that
/// launched the app are handed over last, and the player window is attached in between, so that a question shown for such a link
/// has a window to sit on. Both launch paths of `AppDelegate` use this one sequence; a path that skipped a step would hang its links.
@MainActor
struct FlayerLinkLaunch {
    let confirmer: FlayerLinkConfirmer

    /// Step 1, before anything can be drained: installs the app-wide confirmer.
    static func begin(presenter: @escaping FlayerLinkConfirmer.Presenter = FlayerLinkConfirmer.presentDialog) -> FlayerLinkLaunch {
        FlayerLinkLaunch(confirmer: FlayerLinkConfirmer.install(presenter: presenter))
    }

    /// Steps 2 and 3: the player window exists, so held questions may be shown on it; then `drain` hands over the launch links.
    @discardableResult
    func finish<Result>(window: NSWindow?, drain: () -> Result) -> Result {
        confirmer.attach(window: window)
        return drain()
    }
}
