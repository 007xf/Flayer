import Foundation

extension FlayerWebDAVServer {
    /// Identity includes the account and directory, not a mutable display name or a secret.
    var offlineExportBinding: String {
        let directory = WebDAVClient.directoryURL(baseURL).absoluteString
        return offlineHash("\(id.uuidString)|\(directory.utf8.count):\(directory)|\(userName)")
    }

    fileprivate var supportsPersonalExport: Bool {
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

extension FlayerPreferencesStore {
    /// Stored choice; the master switch separately gates use of the source.
    func offlineExportPermission(for server: FlayerWebDAVServer) -> OfflineExportPermission {
        let key = server.offlineExportBinding
        guard server.supportsPersonalExport,
              value.webDAVServers.contains(where: { $0.offlineExportBinding == key }),
              value.offlineWebDAVGrants?.contains(key) == true else { return .playbackOnly }
        return .clearPersonalFileExport
    }

    func setOfflineExportPermission(_ permission: OfflineExportPermission, for server: FlayerWebDAVServer) throws {
        let key = server.offlineExportBinding
        guard value.webDAVServers.contains(where: { $0.offlineExportBinding == key }) else {
            throw OfflineEpisodeError.notFound
        }
        var next = value
        var grants = next.offlineWebDAVGrants ?? []
        switch permission {
        case .playbackOnly:
            grants.remove(key)
        case .clearPersonalFileExport:
            guard next.vodEnabled else { throw OfflineEpisodeError.disabled }
            guard server.supportsPersonalExport else { throw OfflineEpisodeError.unsupported }
            grants.insert(key)
        }
        next.offlineWebDAVGrants = grants.isEmpty ? nil : grants
        do { try commitVodSupply(next) } catch { throw OfflineEpisodeError.storeUnavailable }
    }

    func revokeChangedOfflineSources(for next: FlayerPreferences) {
        let saved = Set(next.webDAVServers.map(\.offlineExportBinding))
        for (key, grant) in offlineSourceGrants {
            if !next.vodEnabled || (value.offlinePrefetchEnabled && !next.offlinePrefetchEnabled)
                || !saved.contains(key) || next.offlineWebDAVGrants?.contains(key) != true {
                grant.revoke()
                offlineSourceGrants.removeValue(forKey: key)
            }
        }
    }

    /// Construction and eligibility never ask for a password. Only a scoped request can do so.
    func offlineSource(for server: FlayerWebDAVServer) throws -> OfflinePersonalFileSource {
        guard value.vodEnabled else { throw OfflineEpisodeError.disabled }
        guard offlineExportPermission(for: server) == .clearPersonalFileExport else {
            throw OfflineEpisodeError.permissionRequired
        }
        let key = server.offlineExportBinding
        let grant = offlineSourceGrants[key] ?? OfflineWebDAVGrant()
        let current: @Sendable () -> Bool = { [weak grant] in grant?.isActive == true }
        let client = WebDAVClient(baseURL: server.baseURL, requestAuthorization: { url in
            guard current(), WebDAVClient.isInside(url, base: server.baseURL) else {
                throw OfflineEpisodeError.permissionRequired
            }
            guard !server.userName.isEmpty else { return nil }
            let passwords = MediaServerKeychainStore(service: FlayerWebDAVServer.keychainService)
            guard url.scheme?.lowercased() == "https",
                  let password = try? passwords.token(for: server.keychainAccount), !password.isEmpty,
                  current() else { throw OfflineEpisodeError.permissionRequired }
            return "Basic " + Data("\(server.userName):\(password)".utf8).base64EncodedString()
        }, recheckRedirectAuthorization: true, configuration: offlineWebDAVConfiguration,
        downloadDirectory: { WebDAVClient.runDirectory }, retryPolicy: .init())
        let source = try OfflinePersonalFileSource.personalWebDAV(id: server.id, client: client, permission: .clearPersonalFileExport)
        offlineSourceGrants[key] = grant
        return .init(saved: source, binding: key, isCurrent: current, grant: grant)
    }
}
