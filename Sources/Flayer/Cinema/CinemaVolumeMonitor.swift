import Foundation

/// Observes macOS volume mount and unmount notifications so Private Cinema can update USB / external drive
/// availability immediately when a drive is plugged in or ejected — without polling or scanning unregistered `/Volumes`.
@MainActor
public final class CinemaVolumeMonitor {
    public enum Event: Equatable, Sendable {
        case mounted(URL)
        case unmounted(URL)
    }

    private let notificationCenter: NotificationCenter
    private let activityCenter: NotificationCenter
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []
    private var handler: (@MainActor (Event) -> Void)?

    public init(notificationCenter: NotificationCenter? = nil) {
        self.notificationCenter = notificationCenter ?? FlayerPlatformActions.workspaceNotificationCenter
        activityCenter = notificationCenter ?? .default
    }

    deinit {
        for token in tokens {
            notificationCenter.removeObserver(token)
            if activityCenter !== notificationCenter { activityCenter.removeObserver(token) }
        }
    }

    /// Starts observing volume mount and unmount notifications. Calling again replaces the callback without
    /// duplicating observers.
    public func start(onActivation: (@MainActor () -> Void)? = nil, onEvent: @escaping @MainActor (Event) -> Void) {
        handler = onEvent
        guard tokens.isEmpty else { return }
        let mountToken = notificationCenter.addObserver(
            forName: FlayerPlatformActions.volumeDidMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let url = Self.volumeURL(from: notification) else { return }
            MainActor.assumeIsolated {
                self?.handler?(.mounted(url))
            }
        }
        let unmountToken = notificationCenter.addObserver(
            forName: FlayerPlatformActions.volumeDidUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let url = Self.volumeURL(from: notification) else { return }
            MainActor.assumeIsolated {
                self?.handler?(.unmounted(url))
            }
        }
        tokens = [mountToken, unmountToken]
        if let onActivation {
            tokens.append(activityCenter.addObserver(forName: FlayerPlatformActions.appDidBecomeActiveNotification,
                                                      object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onActivation() }
            })
        }
    }

    /// Stops observing volume lifecycle notifications and releases observers.
    public func stop() {
        for token in tokens {
            notificationCenter.removeObserver(token)
            if activityCenter !== notificationCenter { activityCenter.removeObserver(token) }
        }
        tokens.removeAll()
        handler = nil
    }

    nonisolated private static func volumeURL(from notification: Notification) -> URL? {
        if let url = notification.userInfo?[FlayerPlatformActions.volumeURLUserInfoKey] as? URL, url.isFileURL {
            return url.standardizedFileURL
        }
        if let path = notification.userInfo?["NSDevicePath"] as? String, path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return nil
    }
}
