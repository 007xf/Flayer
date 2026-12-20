import Foundation

/// Hidden developer fields for the client identifiers: no user interface, stored in the preferences file. They are used only where
/// the app bundle's `Info.plist` has no identifier. Decoding is tolerant per field, so a file written before they existed, or with
/// one malformed field, still loads. They are device-local: preference export leaves them out and import keeps the current ones.
struct CloudDeveloperSettings: Codable, Equatable, Sendable {
    var oneDriveClientID = ""
    var oneDriveAuthority = "consumers"
    var googleClientID = ""
    var googleClientSecret = "" // decode-only compatibility with old local pre-release configurations
    var googleSecretSlot: String?

    init() {}

    init(from decoder: Decoder) throws {
        // Step one: the container itself may be missing or of the wrong type (the caller falls back to the defaults).
        // Step two: every field on its own, so one bad value does not discard the others.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String { ((try? c.decodeIfPresent(String.self, forKey: key)) ?? nil) ?? "" }
        oneDriveClientID = text(.oneDriveClientID)
        if c.contains(.oneDriveAuthority) { oneDriveAuthority = text(.oneDriveAuthority) }
        googleClientID = text(.googleClientID)
        googleClientSecret = text(.googleClientSecret)
        let slot = text(.googleSecretSlot)
        googleSecretSlot = slot.utf8.count == 32 && slot.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? slot : nil
    }

    private enum CodingKeys: String, CodingKey {
        case oneDriveClientID, oneDriveAuthority, googleClientID, googleClientSecret, googleSecretSlot
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(oneDriveClientID, forKey: .oneDriveClientID)
        try c.encode(oneDriveAuthority, forKey: .oneDriveAuthority)
        try c.encode(googleClientID, forKey: .googleClientID)
        try c.encodeIfPresent(googleSecretSlot, forKey: .googleSecretSlot)
        // Never copy legacy plaintext secrets into new preference files or backups.
    }

    var isEmpty: Bool { self == CloudDeveloperSettings() }
}

/// Which client identifiers this build has. A service without an identifier is not registered and none of its endpoints is reachable.
///
/// For each service the identifier comes from the app bundle's `Info.plist` (`FlayerOneDriveClientID`, `FlayerGoogleClientID`,
/// `FlayerGoogleClientSecret`) and, only when the bundle has none, from the hidden developer field of the preferences. The Google
/// secret always comes from the same source as the Google identifier, so two different projects are never mixed.
struct CloudClientConfiguration: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let oneDriveInfoKey = "FlayerOneDriveClientID"
    static let googleInfoKey = "FlayerGoogleClientID"
    static let googleSecretInfoKey = "FlayerGoogleClientSecret"

    let oneDriveClientID: String?
    let oneDriveAuthority: String
    let googleClientID: String?
    /// Not confidential by Google's own description of desktop clients; sent only when present.
    let googleClientSecret: String?

    init(oneDriveClientID: String? = nil, googleClientID: String? = nil, googleClientSecret: String? = nil, oneDriveAuthority: String = "consumers") {
        let authority = CloudHubClient.normalizedAuthority(oneDriveAuthority)
        self.oneDriveAuthority = authority ?? "consumers"
        self.oneDriveClientID = authority == nil ? nil : Self.clean(oneDriveClientID)
        self.googleClientID = Self.clean(googleClientID)
        self.googleClientSecret = self.googleClientID == nil ? nil : Self.clean(googleClientSecret)
    }

    /// `infoDictionary` is the bundle's; tests pass their own.
    init(infoDictionary: [String: Any]?, developer: CloudDeveloperSettings) {
        func info(_ key: String) -> String? { Self.clean(infoDictionary?[key] as? String) }
        let bundledOneDrive = info(Self.oneDriveInfoKey)
        let oneDrive = bundledOneDrive ?? Self.clean(developer.oneDriveClientID)
        let authority = bundledOneDrive == nil ? developer.oneDriveAuthority : (info("FlayerOneDriveAuthority") ?? "consumers")
        let googleFromBundle = info(Self.googleInfoKey)
        if let googleFromBundle {
            self.init(oneDriveClientID: oneDrive, googleClientID: googleFromBundle, googleClientSecret: info(Self.googleSecretInfoKey), oneDriveAuthority: authority)
        } else {
            self.init(oneDriveClientID: oneDrive, googleClientID: developer.googleClientID, googleClientSecret: developer.googleClientSecret, oneDriveAuthority: authority)
        }
    }

    /// The configuration of the running app.
    static func current(developer: CloudDeveloperSettings, bundle: Bundle = .main, vault: CloudHubSetupVault = .init()) -> CloudClientConfiguration {
        var local = developer
        if clean(bundle.infoDictionary?[googleInfoKey] as? String) == nil, let slot = developer.googleSecretSlot {
            local.googleClientSecret = (try? vault.get(slot)) ?? ""
        }
        return CloudClientConfiguration(infoDictionary: bundle.infoDictionary, developer: local)
    }

    func clientID(for service: CloudService) -> String? {
        switch service {
        case .oneDrive: return oneDriveClientID
        case .googleDrive: return googleClientID
        }
    }

    /// A change to one registration must not cancel or invalidate another service's active grants.
    func agrees(with other: Self, for service: CloudService) -> Bool {
        switch service {
        case .oneDrive: return oneDriveClientID == other.oneDriveClientID && oneDriveAuthority == other.oneDriveAuthority
        case .googleDrive: return googleClientID == other.googleClientID && googleClientSecret == other.googleClientSecret
        }
    }

    func isConfigured(_ service: CloudService) -> Bool { clientID(for: service) != nil }
    var configuredServices: [CloudService] { CloudService.allCases.filter(isConfigured) }

    /// An empty value, whitespace, or a build variable that was never substituted (`$(NAME)`) means "not configured".
    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }

    var description: String { "CloudClientConfiguration(\(configuredServices.map(\.providerKey).joined(separator: ",")))" }
    var debugDescription: String { description }
}
