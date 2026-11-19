import AppKit

/// The user's default web browser and the installed browsers the page helper can read, found through the system's
/// application registry. Nothing is launched and no browser data is read here.
public enum DefaultBrowser {
    static let probeAddress = URL(string: "https://www.youtube.com/")!

    /// The default application for an https address: its name and, when the helper can read it, the helper's browser name.
    public struct Info: Equatable, Sendable {
        public let appName: String?
        public let browser: YtDlpBrowser?
    }

    public static func current(workspace: NSWorkspace = .shared) -> Info {
        guard let appURL = workspace.urlForApplication(toOpen: probeAddress) else { return Info(appName: nil, browser: nil) }
        let bundle = Bundle(url: appURL)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? appURL.deletingPathExtension().lastPathComponent
        return Info(appName: name, browser: bundle?.bundleIdentifier.flatMap(YtDlpBrowser.browser(forBundleIdentifier:)))
    }

    /// The helper's browser name of the default browser, nil when it is none the helper can read.
    public static func currentBrowser() -> YtDlpBrowser? { current().browser }

    /// Where a browser is installed: the chosen one, or the system default when `browser` is nil.
    public static func applicationURL(for browser: YtDlpBrowser?, workspace: NSWorkspace = .shared) -> URL? {
        guard let browser else { return workspace.urlForApplication(toOpen: probeAddress) }
        for id in browser.bundleIdentifiers {
            if let url = workspace.urlForApplication(withBundleIdentifier: id) { return url }
        }
        return nil
    }

    /// The browsers of the list that are installed (shown first in the picker).
    public static func installed(workspace: NSWorkspace = .shared) -> [YtDlpBrowser] {
        YtDlpBrowser.allCases.filter { applicationURL(for: $0, workspace: workspace) != nil }
    }
}
