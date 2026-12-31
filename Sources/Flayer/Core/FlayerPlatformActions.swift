import Foundation

/// Foundation-facing desktop platform boundary for non-UI subsystems (`Core`, `Media`, `DriveBrowser`,
/// `Cinema`, `Flayer/Vod`). Concrete AppKit bindings live in the App composition root (`AppDelegate.swift`).
public enum FlayerPlatformActions {
    /// Matches `NSApplication.willTerminateNotification` without importing AppKit into lower layers.
    public static let appWillTerminateNotification = Notification.Name("NSApplicationWillTerminateNotification")
    public static let appDidBecomeActiveNotification = Notification.Name("NSApplicationDidBecomeActiveNotification")
    /// Matches `NSWorkspace.didMountNotification` without importing AppKit into lower layers.
    public static let volumeDidMountNotification = Notification.Name("NSWorkspaceDidMountNotification")
    /// Matches `NSWorkspace.didUnmountNotification` without importing AppKit into lower layers.
    public static let volumeDidUnmountNotification = Notification.Name("NSWorkspaceDidUnmountNotification")
    /// Matches `NSWorkspace.volumeURLUserInfoKey` without importing AppKit into lower layers.
    public static let volumeURLUserInfoKey = "NSWorkspaceVolumeURLKey"
}
