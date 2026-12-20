import Foundation
@preconcurrency import UserNotifications

public enum VodFollowNotificationAuthorization: Equatable, Sendable {
    case notDetermined, denied, authorized, provisional, unavailable
}

@MainActor public protocol VodFollowNotifying: AnyObject {
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)? { get set }
    func authorization() async -> VodFollowNotificationAuthorization
    func requestAuthorization() async throws -> VodFollowNotificationAuthorization
    func post(_ event: VodFollowEvent, title: String) async throws
}

/// Keep existing send-only integrations source compatible.
public extension VodFollowNotifying {
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)? {
        get { nil }
        set {}
    }
}

/// The macOS center owns its delegate weakly. The discovery center retains this adapter for the session.
@MainActor final class VodSystemFollowNotifier: NSObject, VodFollowNotifying, UNUserNotificationCenterDelegate {
    private weak var installedCenter: UNUserNotificationCenter?
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)? {
        didSet {
            if onNotificationOpened != nil { _ = center }
            else if let installedCenter, installedCenter.delegate === self { installedCenter.delegate = nil }
        }
    }

    private var center: UNUserNotificationCenter? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", bundle.bundleIdentifier != nil,
              bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
              NSClassFromString("XCTestCase") == nil else { return nil }
        let service = UNUserNotificationCenter.current()
        // Never replace another feature's delegate or present an unsuppressed follow notification.
        guard service.delegate == nil || service.delegate === self else { return nil }
        if service.delegate == nil { service.delegate = self }
        installedCenter = service
        return service
    }

    nonisolated func foregroundPresentation() -> UNNotificationPresentationOptions { [] }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        foregroundPresentation()
    }

    nonisolated static func openedEventID(identifier: String, action: String) -> VodFollowEvent.ID? {
        guard action == UNNotificationDefaultActionIdentifier else { return nil }
        return UUID(uuidString: identifier)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let id = Self.openedEventID(
            identifier: response.notification.request.identifier, action: response.actionIdentifier
        ) else { return }
        await MainActor.run { [weak self] in self?.onNotificationOpened?(id) }
    }

    func authorization() async -> VodFollowNotificationAuthorization {
        guard let center else { return .unavailable }
        return await withCheckedContinuation { continuation in
            center.getNotificationSettings { @Sendable settings in
                let result: VodFollowNotificationAuthorization
                switch settings.authorizationStatus {
                case .notDetermined: result = .notDetermined
                case .denied: result = .denied
                case .authorized: result = .authorized
                case .provisional: result = .provisional
                default: result = .unavailable
                }
                continuation.resume(returning: result)
            }
        }
    }

    func requestAuthorization() async throws -> VodFollowNotificationAuthorization {
        guard let center else { return .unavailable }
        _ = try await center.requestAuthorization(options: [.alert])
        return await authorization()
    }

    func post(_ event: VodFollowEvent, title: String) async throws {
        guard let center else { throw VodFollowError.unavailable }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = event.kind == .qualityUpgrade ? FL("下一集有更清晰的线路") : FL("有新剧集可观看")
        let request = UNNotificationRequest(identifier: event.id.uuidString, content: content, trigger: nil)
        try await center.add(request)
    }
}
