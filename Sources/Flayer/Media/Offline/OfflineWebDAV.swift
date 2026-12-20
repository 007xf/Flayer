import Foundation

extension FlayerWebDAVServer {
    /// Identity includes the account and directory, not a mutable display name or a secret.
    var offlineExportBinding: String {
        let directory = WebDAVClient.directoryURL(baseURL).absoluteString
        return offlineHash("\(id.uuidString)|\(directory.utf8.count):\(directory)|\(userName)")
    }

    var supportsPersonalExport: Bool {
        OfflinePersonalFileSource.clean(baseURL)
            && !WebDAVClient.hasEncodedSeparatorOrDot(baseURL)
            && (userName.isEmpty || baseURL.scheme?.lowercased() == "https")
            && !userName.contains(":") && userName.utf8.count <= 256
            && (try? Self.validatedBaseURL(baseURL.absoluteString)) != nil
    }
}

/// A revoked snapshot never becomes usable again, including after a later opt-in.
final class OfflineWebDAVGrant: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var cancellations: [UUID: @Sendable () -> Void] = [:]
    var isActive: Bool { lock.withLock { active } }

    /// Register atomically with the current grant. Neither callback runs under the lock.
    func onRevoke(_ cancel: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let id = UUID()
        let installed = lock.withLock {
            guard active else { return false }
            cancellations[id] = cancel
            return true
        }
        if !installed { cancel() }
        return { [weak self] in self?.unregister(id) }
    }

    private func unregister(_ id: UUID) {
        lock.withLock { cancellations[id] = nil }
    }

    func revoke() {
        let pending = lock.withLock {
            active = false
            let pending = Array(cancellations.values)
            cancellations.removeAll()
            return pending
        }
        for cancel in pending { cancel() }
    }

    deinit { revoke() }
}
