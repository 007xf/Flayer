import Foundation

/// Only a desktop OAuth client export is accepted. No URLs or credentials from another client type
/// can steer the authorization flow. All service endpoints are compiled-in; no network work here.
struct CloudHubClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let service: CloudService
    let id: String
    let googleSecret: String?
    var microsoftAuthority = "consumers"
    var description: String { "CloudHubClient(" + service.providerKey + ")" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    static func normalizedAuthority(_ authority: String) -> String? {
        let value = authority.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["consumers", "organizations", "common"].contains(value) { return value }
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else { return nil }
        return value
    }

    static func identifier(_ text: String, service: CloudService, microsoftAuthority: String = "consumers") throws -> Self {
        let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch service {
        case .oneDrive:
            guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id.lowercased() else { throw Failure.invalid }
        case .googleDrive:
            let suffix = ".apps.googleusercontent.com"
            guard id.hasSuffix(suffix), id.utf8.count <= 255, id.count > suffix.count,
                  id.dropLast(suffix.count).utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }) else { throw Failure.invalid }
        }
        guard let authority = normalizedAuthority(microsoftAuthority) else { throw Failure.invalid }
        return .init(service: service, id: id, googleSecret: nil, microsoftAuthority: authority)
    }

    static func installedGoogle(_ data: Data) throws -> Self {
        struct Envelope: Decodable {
            struct Installed: Decodable { let client_id: String; let client_secret: String? }
            let installed: Installed
        }
        guard data.count <= 64 * 1024, let payload = try? JSONDecoder().decode(Envelope.self, from: data).installed else { throw Failure.invalid }
        let id = try identifier(payload.client_id, service: .googleDrive).id
        let secret = payload.client_secret.flatMap { $0.isEmpty ? nil : $0 }
        guard secret.map({ $0.utf8.count <= 4096 && $0.utf8.allSatisfy { (33...126).contains($0) } }) ?? true else { throw Failure.invalid }
        return .init(service: .googleDrive, id: id, googleSecret: secret)
    }

    enum Failure: Error, LocalizedError {
        case invalid, linked, locked
        var errorDescription: String? {
            switch self {
            case .invalid: return FL("无效的本机 OAuth 客户端配置")
            case .linked: return FL("请先移除这个服务的已连接账户，再更换客户端")
            case .locked: return FL("此客户端由应用预配置")
            }
        }
    }
}

struct CloudHubSetupVault: Sendable {
    let store: any TranslationCredentialStoring & Sendable
    init(store: any TranslationCredentialStoring & Sendable = TranslationCredentialStore(service: "org.flayer.cloud.desktop-config")) {
        self.store = store
    }
    func get(_ key: String) throws -> String? { try store.token(for: key) }
    func set(_ value: String?, key: String) throws { try store.setToken(value, for: key) }
}

extension CloudDeveloperSettings {
    /// Write a freshly allocated slot before persisting its reference. A failed preference save
    /// retains the existing registration and destroys the provisional slot. The optional Google
    /// *desktop client* secret is never copied to preferences, logs or a portable export.
    func replacing(with client: CloudHubClient, vault: CloudHubSetupVault,
                   commit: (CloudDeveloperSettings) throws -> Void) throws {
        var next = self
        switch client.service {
        case .oneDrive:
            next.oneDriveClientID = client.id
            next.oneDriveAuthority = client.microsoftAuthority
            try commit(next)
        case .googleDrive:
            // Re-saving the same identifier without a new JSON must not discard its working registration.
            let sameID = googleClientID == client.id
            let proposed = client.googleSecret ?? (sameID && !googleClientSecret.isEmpty ? googleClientSecret : nil)
            if proposed == nil, sameID { try commit(self); return }
            let old = googleSecretSlot
            let slot = proposed == nil ? nil : CloudRandom.accountKey()
            if let secret = proposed, let slot {
                do { try vault.set(secret, key: slot) } catch { throw CloudError(.keychain, service: .googleDrive) }
            }
            next.googleClientID = client.id
            next.googleClientSecret = ""
            next.googleSecretSlot = slot
            do { try commit(next) } catch {
                if let slot { try? vault.set(nil, key: slot) }
                throw error
            }
            if let old { try? vault.set(nil, key: old) }
        }
    }
}

/// These routes open the shared account manager. Even a missing registration is actionable:
/// it opens the local setup sheet, never an external browser or an inert placeholder.
enum CloudHubRouting {
    static let addMenuServices: [CloudService] = [.oneDrive, .googleDrive]
    static func account(forDrive id: String, in accounts: [CloudAccount]) -> CloudAccount? {
        accounts.first { CloudDriveAddress(service: $0.service, accountKey: $0.id).driveID == id }
    }
}
