import Foundation

/// A secret that cannot be printed by accident: every text form hides the value. The only way to the value is `reveal()`,
/// which clients use only when constructing provider requests.
public struct MetadataSecret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String
    init(_ value: String) { self.value = value }
    func reveal() -> String { value }
    public var description: String { "<key>" }
    public var debugDescription: String { "<key>" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Where a provider key came from. The value is never part of this.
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

/// The release-only resource `Contents/Resources/MetadataKeys.json` (format 1) may contain both
/// `tmdb` and `opensubtitles`; the source tree contains neither value. TMDB prefers the user's
/// saved key (Keychain service `org.flayer.metadata`, account `tmdb-api-key`). OpenSubtitles
/// prefers the bundled application key and uses a saved key only when no bundled one is available.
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

    private var credentials: any TranslationCredentialStoring { (store ?? .system(service: Self.service)).base }

    private func savedKey() -> String? {
        guard !isolated, let token = (try? credentials.token(for: Self.tmdbAccount)) ?? nil else { return nil }
        return Self.normalized(token)
    }

    private func bundledValue(_ field: String) -> String? {
        guard !isolated, let data = bundleResource(), data.count <= Self.bundleResourceLimit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ArtworkJSON.int(object["format"]) == 1 else { return nil }
        return object[field] as? String
    }

    private func builtInKey() -> String? { bundledValue("tmdb").flatMap(Self.normalized) }

    public func builtInOpenSubtitlesKey() -> MetadataSecret? {
        guard let raw = bundledValue("opensubtitles") else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (20...64).contains(value.utf8.count), value.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        }) else { return nil }
        return MetadataSecret(value)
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
