import Foundation

/// A secret that cannot be printed by accident: every text form hides the value. The only way to the value is `reveal()`,
/// which the TMDB client calls when it builds its one request address.
public struct MetadataSecret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String
    init(_ value: String) { self.value = value }
    func reveal() -> String { value }
    public var description: String { "<key>" }
    public var debugDescription: String { "<key>" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Where the TMDB key came from. The value is never part of this.
public enum MetadataKeyOrigin: String, Sendable, Equatable {
    /// The user saved it in Settings (Keychain service `org.flayer.metadata`).
    case saved
    /// The release build placed it in the application bundle (`Contents/Resources/MetadataKeys.json`).
    case builtIn
}

public struct ResolvedMetadataKey: Sendable, Equatable {
    public let secret: MetadataSecret
    public let origin: MetadataKeyOrigin
}

/// Credential holders are the same ones the subtitle code uses, and they are not `Sendable`: this box says that the real
/// Keychain store is safe to call from any thread and that a test double is used from one place at a time.
public struct MetadataCredentialStore: @unchecked Sendable {
    let base: any TranslationCredentialStoring
    public init(_ base: any TranslationCredentialStoring) { self.base = base }
}

/// The TMDB key, in this order:
///  1. a key the user saved (Keychain service `org.flayer.metadata`, account `tmdb-api-key`),
///  2. a key the release build placed in the bundle: `Contents/Resources/MetadataKeys.json`, a JSON object
///     `{"format": 1, "tmdb": "<32 hexadecimal digits>"}` that the source tree never contains.
/// No key means the TMDB steps are skipped without a word. In a UI-test or snapshot run nothing is read: the Keychain is
/// not touched and no key is returned.
public struct MetadataKeyLookup: Sendable {
    public static let service = "org.flayer.metadata"
    public static let tmdbAccount = "tmdb-api-key"
    public static let bundleResourceName = "MetadataKeys"
    public static let bundleResourceExtension = "json"
    static let bundleResourceLimit = 4096

    private let store: MetadataCredentialStore?
    private let bundleResource: @Sendable () -> Data?
    private let isolated: Bool

    /// `store` nil means "the real Keychain store" (created only when it is first needed).
    public init(store: MetadataCredentialStore? = nil, bundleResource: @escaping @Sendable () -> Data? = { MetadataKeyLookup.mainBundleResource() },
                isolated: Bool = ArtworkOnlineEnvironment.isIsolated) {
        self.store = store
        self.bundleResource = bundleResource
        self.isolated = isolated
    }

    public static func mainBundleResource() -> Data? {
        guard let url = Bundle.main.url(forResource: bundleResourceName, withExtension: bundleResourceExtension),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= bundleResourceLimit else { return nil }
        return try? Data(contentsOf: url)
    }

    /// A v3 TMDB key is 32 hexadecimal digits.
    public static func normalized(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 32, trimmed.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else { return nil }
        return trimmed
    }

    private var credentials: any TranslationCredentialStoring { store?.base ?? TranslationCredentialStore(service: Self.service) }

    private func savedKey() -> String? {
        guard !isolated, let token = (try? credentials.token(for: Self.tmdbAccount)) ?? nil else { return nil }
        return Self.normalized(token)
    }

    private func builtInKey() -> String? {
        guard !isolated, let data = bundleResource(), data.count <= Self.bundleResourceLimit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ArtworkJSON.int(object["format"]) == 1, let text = object["tmdb"] as? String else { return nil }
        return Self.normalized(text)
    }

    public func tmdbKey() -> ResolvedMetadataKey? {
        if let saved = savedKey() { return ResolvedMetadataKey(secret: MetadataSecret(saved), origin: .saved) }
        if let builtIn = builtInKey() { return ResolvedMetadataKey(secret: MetadataSecret(builtIn), origin: .builtIn) }
        return nil
    }

    public var hasSavedKey: Bool { !isolated && credentials.hasToken(for: Self.tmdbAccount) }
    public var hasBuiltInKey: Bool { builtInKey() != nil }

    /// Saves a key the user typed. False (and nothing saved) when it is not 32 hexadecimal digits.
    @discardableResult
    public func saveTMDBKey(_ text: String) throws -> Bool {
        guard !isolated, let key = Self.normalized(text) else { return false }
        try credentials.setToken(key, for: Self.tmdbAccount)
        return true
    }

    public func removeSavedTMDBKey() throws {
        guard !isolated else { return }
        try credentials.setToken(nil, for: Self.tmdbAccount)
    }
}
