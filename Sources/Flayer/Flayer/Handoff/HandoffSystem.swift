import AppKit

/// What an installed application is, as far as the hand-off cares.
struct HandoffApplication: Equatable, Sendable {
    let url: URL
    let bundleIdentifier: String?
    let displayName: String
}

/// The seam between the hand-off and the operating system. The live implementation talks to `NSWorkspace` and launches
/// applications, so **no test uses it**; tests use `FakeHandoffSystem`, which records every call.
@MainActor
protocol HandoffSystem: AnyObject {
    /// Applications able to open `url` (`NSWorkspace.urlsForApplications(toOpen:)`), best match first. `url` is a magnet
    /// URL or a file URL; only its scheme or type matters for the answer.
    func applications(toOpen url: URL) -> [HandoffApplication]
    /// The installed application with this bundle identifier, nil when there is none.
    func application(forBundleIdentifier identifier: String) -> HandoffApplication?
    /// Opens `urls` with the application at `applicationURL`.
    func open(_ urls: [URL], withApplicationAt applicationURL: URL) async throws
    /// Launches (or activates) the application at `applicationURL` without opening anything in it.
    func openApplication(at applicationURL: URL) async throws
    /// Selects `files` in a Finder window.
    func reveal(_ files: [URL])
    /// Replaces the contents of the general pasteboard with `text`.
    func copyToPasteboard(_ text: String)
    /// Flayer's own bundle, so that it can be taken out of every list.
    var ownBundleURL: URL { get }
    var ownBundleIdentifier: String? { get }
}

/// The live implementation. Launches applications; never used in a test.
@MainActor
final class LiveHandoffSystem: HandoffSystem {
    private let workspace: NSWorkspace
    init(workspace: NSWorkspace = .shared) { self.workspace = workspace }

    func applications(toOpen url: URL) -> [HandoffApplication] {
        workspace.urlsForApplications(toOpen: url).map(describe)
    }

    func application(forBundleIdentifier identifier: String) -> HandoffApplication? {
        workspace.urlForApplication(withBundleIdentifier: identifier).map(describe)
    }

    private func describe(_ url: URL) -> HandoffApplication {
        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        return HandoffApplication(url: url, bundleIdentifier: bundle?.bundleIdentifier, displayName: name)
    }

    func open(_ urls: [URL], withApplicationAt applicationURL: URL) async throws {
        _ = try await workspace.open(urls, withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration())
    }

    func openApplication(at applicationURL: URL) async throws {
        _ = try await workspace.openApplication(at: applicationURL, configuration: NSWorkspace.OpenConfiguration())
    }

    func reveal(_ files: [URL]) { workspace.activateFileViewerSelecting(files) }

    func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    var ownBundleURL: URL { Bundle.main.bundleURL }
    var ownBundleIdentifier: String? { Bundle.main.bundleIdentifier }
}

/// A recording stand-in for tests and render fixtures. Launches nothing and touches no pasteboard.
@MainActor
final class FakeHandoffSystem: HandoffSystem {
    enum Call: Equatable {
        case applicationsToOpen(URL)
        case open([URL], applicationURL: URL)
        case openApplication(URL)
        case reveal([URL])
        case copy(String)
    }

    /// What `applications(toOpen:)` answers, by scheme ("magnet") or lower-case file extension ("torrent"), best match first.
    var handlers: [String: [HandoffApplication]] = [:]
    /// Installed applications by bundle identifier (`application(forBundleIdentifier:)`).
    var installed: [String: HandoffApplication] = [:]
    var ownBundleURL = URL(fileURLWithPath: "/Fixture/Applications/Flayer.app")
    var ownBundleIdentifier: String? = "org.flayer.fixture"
    /// An error to throw from `open` and `openApplication`.
    var failure: (any Error)?
    private(set) var calls: [Call] = []

    func applications(toOpen url: URL) -> [HandoffApplication] {
        calls.append(.applicationsToOpen(url))
        return handlers[url.isFileURL ? url.pathExtension.lowercased() : (url.scheme ?? "").lowercased()] ?? []
    }

    func application(forBundleIdentifier identifier: String) -> HandoffApplication? { installed[identifier] }

    func open(_ urls: [URL], withApplicationAt applicationURL: URL) async throws {
        calls.append(.open(urls, applicationURL: applicationURL))
        if let failure { throw failure }
    }

    func openApplication(at applicationURL: URL) async throws {
        calls.append(.openApplication(applicationURL))
        if let failure { throw failure }
    }

    func reveal(_ files: [URL]) { calls.append(.reveal(files)) }
    func copyToPasteboard(_ text: String) { calls.append(.copy(text)) }

    /// Every call except the read-only queries.
    var actions: [Call] {
        calls.filter { if case .applicationsToOpen = $0 { return false }; return true }
    }

    func clearCalls() { calls.removeAll() }
}
