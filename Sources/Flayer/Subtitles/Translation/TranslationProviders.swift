import Foundation
import Security
import LocalAuthentication
import os
#if canImport(Translation)
import Translation
#endif

/// Only the account identifier belongs in app settings. The token belongs in Keychain.
public protocol TranslationCredentialStoring {
    func token(for account: String) throws -> String?
    func tokenForRequest(_ account: String) async throws -> String?
    func hasToken(for account: String) -> Bool
    func setToken(_ token: String?, for account: String) throws
    func isAccessDenied(for account: String) -> Bool
    func retryAfterDenial(account: String)
}

public extension TranslationCredentialStoring {
    func tokenForRequest(_ account: String) async throws -> String? { try token(for: account) }
    func hasToken(for account: String) -> Bool { (try? token(for: account)) != nil }
    func isAccessDenied(for account: String) -> Bool { false }
    func retryAfterDenial(account: String) {}
}

protocol TranslationCredentialBackend: Sendable {
    func readData(service: String, account: String) -> (OSStatus, Data?)
    func readAttributes(service: String, account: String) -> OSStatus
    func write(_ data: Data, service: String, account: String) -> OSStatus
    func delete(service: String, account: String) -> OSStatus
}

public struct TranslationCredentialStore: TranslationCredentialStoring, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let service: String
    private let backend: any TranslationCredentialBackend

    private struct Key: Hashable, Sendable { let service: String; let account: String }
    private static let session = OSAllocatedUnfairLock(initialState: [Key: Entry]())

    public init(service: String = "org.flayer.translation") {
        self.init(service: service, backend: SystemTranslationCredentialBackend())
    }

    init(service: String, backend: any TranslationCredentialBackend) {
        self.service = service
        self.backend = backend
    }

    public var description: String { "TranslationCredentialStore" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    func entry(for account: String) -> Entry {
        let key = Key(service: service, account: account)
        return Self.session.withLock { entries in
            if let entry = entries[key] { return entry }
            let entry = Entry()
            entries[key] = entry
            return entry
        }
    }

    public func token(for account: String) throws -> String? {
        try entry(for: account).token {
            let (status, data) = backend.readData(service: service, account: account)
            if status == errSecItemNotFound { return .success(nil) }
            guard status == errSecSuccess, let data, let token = String(data: data, encoding: .utf8) else {
                return .failure(.keychain(status))
            }
            return .success(token)
        }
    }

    public func tokenForRequest(_ account: String) async throws -> String? {
        try Task.checkCancellation()
        let value: String? = try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result { try self.token(for: account) }) }
        }
        try Task.checkCancellation(); return value
    }
    public func hasToken(for account: String) -> Bool {
        entry(for: account).hasToken { backend.readAttributes(service: service, account: account) }
    }

    public func isAccessDenied(for account: String) -> Bool { entry(for: account).isAccessDenied }
    public func retryAfterDenial(account: String) { entry(for: account).retryAfterDenial() }

    static func isDenial(_ status: OSStatus) -> Bool {
        status == errSecUserCanceled || status == errSecAuthFailed
    }

    public func setToken(_ token: String?, for account: String) throws {
        let value = token.flatMap { $0.isEmpty ? nil : $0 }
        try entry(for: account).setToken(value) {
            if let value { return backend.write(Data(value.utf8), service: service, account: account) }
            return backend.delete(service: service, account: account)
        }
    }

    // Each item has its own condition. A data read releases it while the Keychain is busy,
    // so an attributes-only presence probe can still proceed while a data read is in flight.
    final class Entry: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        private typealias TokenResult = Result<String?, SubtitleTranslationError>
        private final class Read { var result: TokenResult? }
        private let condition = NSCondition()
        private var activeRead: Read?
        private var cachedToken: TokenResult?
        private var presence: Bool?
        private var probing = false, writing = false
        private var waiters = 0
        /// Test hook: called under the lock with the number of callers now waiting on the in-flight read.
        var waiterObserver: (@Sendable (Int) -> Void)?

        var description: String { "TranslationCredentialStore.Entry" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [:]) }

        func token(read: () -> Result<String?, SubtitleTranslationError>) throws -> String? {
            condition.lock()
            defer { condition.unlock() }
            while writing { condition.wait() }
            if let activeRead {
                // This flight's result still belongs to its waiters even when a transient
                // error leaves the cache empty for the next caller.
                waiters += 1
                waiterObserver?(waiters)
                defer { waiters -= 1 }
                while true {
                    if let result = activeRead.result { return try result.get() }
                    condition.wait()
                }
            }
            if let cachedToken { return try cachedToken.get() }
            let flight = Read()
            activeRead = flight
            condition.unlock()
            let result = read()
            condition.lock()
            switch result {
            case .success(let value):
                cachedToken = result
                presence = value != nil
            case .failure(.keychain(let status)) where TranslationCredentialStore.isDenial(status):
                cachedToken = result
            case .failure:
                break
            }
            flight.result = result
            activeRead = nil
            condition.broadcast()
            return try result.get()
        }

        func hasToken(readAttributes: () -> OSStatus) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while writing || probing { condition.wait() }
            if let presence { return presence }
            if case .failure? = cachedToken { return false }
            probing = true; condition.unlock()
            let status = readAttributes()
            condition.lock(); probing = false; condition.broadcast()
            if let presence { return presence }
            if case .failure? = cachedToken { return false }
            switch status {
            case errSecSuccess:
                presence = true
                return true
            case errSecItemNotFound:
                cachedToken = .success(nil)
                presence = false
            case let status where TranslationCredentialStore.isDenial(status):
                cachedToken = .failure(.keychain(status))
            default:
                break
            }
            return false
        }

        var isAccessDenied: Bool {
            condition.lock()
            defer { condition.unlock() }
            if case .failure? = cachedToken { return true }
            return false
        }

        func retryAfterDenial() {
            condition.lock()
            defer { condition.unlock() }
            if case .failure? = cachedToken { cachedToken = nil }
        }

        func setToken(_ token: String?, write: () -> OSStatus) throws {
            condition.lock()
            defer { condition.unlock() }
            while activeRead != nil || probing || writing { condition.wait() }
            writing = true; condition.unlock()
            let status = write()
            condition.lock(); writing = false; condition.broadcast()
            guard status == errSecSuccess || (token == nil && status == errSecItemNotFound) else {
                cachedToken = nil
                presence = nil
                throw SubtitleTranslationError.keychain(status)
            }
            cachedToken = .success(token)
            presence = token != nil
        }
    }
}

private struct SystemTranslationCredentialBackend: TranslationCredentialBackend {
    private func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private func read(service: String, account: String, returning attribute: CFString) -> (OSStatus, CFTypeRef?) {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = query(service: service, account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        query[attribute as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        return (status, value)
    }

    func readData(service: String, account: String) -> (OSStatus, Data?) {
        let (status, value) = read(service: service, account: account, returning: kSecReturnData)
        return (status, value as? Data)
    }

    func readAttributes(service: String, account: String) -> OSStatus {
        read(service: service, account: account, returning: kSecReturnAttributes).0
    }

    func write(_ data: Data, service: String, account: String) -> OSStatus {
        var item = query(service: service, account: account)
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil)
    }

    func delete(service: String, account: String) -> OSStatus {
        SecItemDelete(query(service: service, account: account) as CFDictionary)
    }
}

protocol DeepLXTokenMigrationPreferences {
    func bool(forKey key: String) -> Bool
    func string(forKey key: String) -> String?
    func set(_ value: Bool, forKey key: String)
}

extension UserDefaults: DeepLXTokenMigrationPreferences {}

public struct DeepLXConfiguration: Codable, Sendable {
    private static let tokenAccountPrefix = "flayer.deeplx."

    /// Full POST endpoint, e.g. http://127.0.0.1:1188/translate. No implicit hosted service.
    public let endpoint: URL
    public let tokenAccount: String?
    public let timeout: TimeInterval
    public let maximumRetries: Int
    public init(endpoint: URL, tokenAccount: String? = nil, timeout: TimeInterval = 30, maximumRetries: Int = 2) {
        self.endpoint = endpoint; self.tokenAccount = tokenAccount
        self.timeout = min(120, max(1, timeout.isFinite ? timeout : 30))
        self.maximumRetries = min(3, max(0, maximumRetries))
    }

    static func validatedEndpoint(_ address: String) -> URL? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), tokenAccount(for: url) != nil else { return nil }
        return url
    }

    /// Only scheme, host and port identify a stored token.
    static func tokenAccount(for endpoint: URL) -> String? {
        guard let host = endpoint.host?.lowercased(), !host.isEmpty,
              let scheme = endpoint.scheme?.lowercased(),
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)) else { return nil }
        return tokenAccountPrefix + OpenAICompatibleConfiguration.origin(of: endpoint)
    }

    /// An explicit Save or Test after a denied launch-time migration: forget the denial and run the migration again.
    static func retryDeferredLegacyMigration(defaults: any DeepLXTokenMigrationPreferences = UserDefaults.standard,
                                             credentials: any TranslationCredentialStoring = TranslationCredentialStore()) {
        let deniedKey = "flayer.translate.didDeferDeniedDeepLXTokenMigration"
        guard defaults.bool(forKey: deniedKey) else { return }
        defaults.set(false, forKey: deniedKey)
        credentials.retryAfterDenial(account: tokenAccountPrefix + "default")
        migrateLegacyToken(defaults: defaults, credentials: credentials)
    }

    static func migrateLegacyToken(defaults: any DeepLXTokenMigrationPreferences = UserDefaults.standard,
                                   credentials: any TranslationCredentialStoring = TranslationCredentialStore()) {
        let migratedKey = "flayer.translate.didMigrateDeepLXToken"
        let deniedKey = "flayer.translate.didDeferDeniedDeepLXTokenMigration"
        let legacyAccount = tokenAccountPrefix + "default"
        guard !defaults.bool(forKey: migratedKey), !defaults.bool(forKey: deniedKey) else { return }
        let legacyToken: String?
        do {
            legacyToken = try credentials.token(for: legacyAccount)
        } catch SubtitleTranslationError.keychain(let status) where TranslationCredentialStore.isDenial(status) {
            // Leave a possibly existing item untouched. A later launch should not prompt again
            // or move that credential to an endpoint edited after access was denied.
            defaults.set(true, forKey: deniedKey)
            return
        } catch { return }
        guard let token = legacyToken else {
            defaults.set(true, forKey: migratedKey)
            return
        }

        // A failed Keychain operation must not let a later endpoint edit rescope this token.
        defaults.set(true, forKey: migratedKey)
        defer { try? credentials.setToken(nil, for: legacyAccount) }
        if let address = defaults.string(forKey: "flayer.translate.deeplxEndpoint"),
           let endpoint = validatedEndpoint(address), let account = tokenAccount(for: endpoint) {
            do {
                if try credentials.token(for: account) == nil {
                    try credentials.setToken(token, for: account)
                }
            } catch {
                return
            }
        }
    }
}

/// DeepLX's JSON API (not the different official DeepL /v2/translate API).
/// Docs: https://deeplx.owo.network/endpoints/free.html
/// This provider never logs request text, URL, token, error body or translated content.
public final class DeepLXSubtitleTranslator: SubtitleTextTranslating {
    private let configuration: DeepLXConfiguration
    private let credentials: any TranslationCredentialStoring
    private let session: URLSession
    private let ownsSession: Bool
    deinit { if ownsSession { session.finishTasksAndInvalidate() } }
    private let maximumResponseBytes = 1024 * 1024

    public init(configuration: DeepLXConfiguration,
                credentials: any TranslationCredentialStoring = TranslationCredentialStore(),
                session: URLSession? = nil) throws {
        guard let expectedAccount = DeepLXConfiguration.tokenAccount(for: configuration.endpoint) else {
            throw SubtitleTranslationError.invalidEndpoint
        }
        if let account = configuration.tokenAccount, account != expectedAccount {
            throw FlayerError(category: .translationAuth, message: FL("翻译凭证格式无效，请重新输入。"), recoveries: [.openSettings(.translation)])
        }
        self.configuration = configuration; self.credentials = credentials
        ownsSession = session == nil
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = configuration.timeout
            config.timeoutIntervalForResource = configuration.timeout
            config.httpCookieStorage = nil
            config.urlCache = nil; config.urlCredentialStorage = nil; config.httpShouldSetCookies = false
            self.session = URLSession(configuration: config, delegate: TranslationNoRedirectDelegate(), delegateQueue: nil)
        }
    }

    public func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 64 * 1024 else {
            throw SubtitleTranslationError.invalidTranslation
        }
        let chunks = try Self.chunks(text, maximumUTF16Units: 1400)
        var result = ""
        for chunk in chunks {
            let translated = try await translateChunk(chunk.text, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
            result += translated.trimmingCharacters(in: .whitespacesAndNewlines) + chunk.separator
        }
        return result
    }

    private func translateChunk(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let account = configuration.tokenAccount, let token = try await credentials.tokenForRequest(account), !token.isEmpty {
            guard !token.contains("\r"), !token.contains("\n") else { throw SubtitleTranslationError.invalidResponse }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(DeepLXRequest(text: text, source_lang: Self.languageCode(sourceLanguage), target_lang: Self.languageCode(targetLanguage)))
        for attempt in 0...configuration.maximumRetries {
            try Task.checkCancellation()
            let data: Data, http: HTTPURLResponse
            do { (data, http) = try await SubtitleHTTPBody(maximum: maximumResponseBytes).read(request, using: session) }
            catch SubtitleHTTPBody.Failure.tooLarge { throw SubtitleTranslationError.responseTooLarge }
            catch SubtitleHTTPBody.Failure.invalidResponse { throw SubtitleTranslationError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else {
                if [429, 503].contains(http.statusCode), attempt < configuration.maximumRetries {
                    let backoff = min(5, max(0.1, SubtitleHTTPBody.retryAfter(http.value(forHTTPHeaderField: "Retry-After")) ?? (0.5 * pow(2, Double(attempt)))))
                    try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                    continue
                }
                throw SubtitleTranslationError.http(http.statusCode)
            }
            try Task.checkCancellation()
            guard let result = try? JSONDecoder().decode(DeepLXResponse.self, from: data), result.code == 200,
                  let translated = result.data, !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SubtitleTranslationError.invalidResponse
            }
            return translated
        }
        throw SubtitleTranslationError.invalidResponse
    }

    /// Current DeepLX anonymous endpoints cap requests at 1500 UTF-16 units.
    /// Leave headroom, split at whitespace when available, never split a grapheme.
    private static func chunks(_ text: String, maximumUTF16Units: Int) throws -> [(text: String, separator: String)] {
        var chunks: [(String, String)] = []
        var start = text.startIndex
        while start < text.endIndex {
            var cursor = start
            var units = 0
            var lastWhitespace: String.Index?
            while cursor < text.endIndex {
                let next = text.index(after: cursor)
                let count = text[cursor..<next].utf16.count
                if units + count > maximumUTF16Units { break }
                units += count
                cursor = next
                if text[text.index(before: cursor)].isWhitespace { lastWhitespace = cursor }
            }
            guard cursor > start else { throw SubtitleTranslationError.invalidTranslation }
            if cursor < text.endIndex, let whitespace = lastWhitespace,
               text[start..<whitespace].utf16.count > maximumUTF16Units / 2 { cursor = whitespace }
            let raw = String(text[start..<cursor])
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw SubtitleTranslationError.invalidTranslation }
            let separator = cursor < text.endIndex && raw.last?.isWhitespace == true ? " " : ""
            chunks.append((trimmed, separator))
            start = cursor
        }
        return chunks
    }

    private static func languageCode(_ language: String) -> String {
        let lower = language.lowercased().replacingOccurrences(of: "_", with: "-")
        if lower == "auto" { return "auto" }
        if lower == "zh-hans" || lower == "zh-cn" { return "ZH" }
        if lower == "zh-hant" || lower == "zh-tw" { return "ZH-HANT" }
        return lower.uppercased()
    }
}

private struct DeepLXRequest: Encodable { let text: String; let source_lang: String; let target_lang: String }
private struct DeepLXResponse: Decodable { let code: Int; let data: String? }

final class TranslationNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never send a configured token to a redirect destination.
        completionHandler(nil)
    }
}

#if canImport(Translation)
/// The same session adapter also accepts macOS 15+ sessions supplied by SwiftUI .translationTask.
/// Keep all calls on the actor that owns the session; Apple's session is not Sendable.
@available(macOS 15.0, *)
@MainActor
public final class AppleSubtitleTranslator: @preconcurrency SubtitleTextTranslating {
    private let session: TranslationSession
    public init(session: TranslationSession) { self.session = session }

    /// A real headless API, available on macOS 26+. It never downloads models silently.
    @available(macOS 26.0, *)
    public convenience init(installedSource sourceLanguage: String, targetLanguage: String) throws {
        guard !sourceLanguage.isEmpty, sourceLanguage.lowercased() != "auto" else { throw SubtitleTranslationError.sourceLanguageRequired }
        self.init(session: TranslationSession(installedSource: Locale.Language(identifier: sourceLanguage), target: Locale.Language(identifier: targetLanguage)))
    }

    public func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        try Task.checkCancellation()
        if #available(macOS 26.0, *), !(await session.isReady) { throw SubtitleTranslationError.appleModelsNotInstalled }
        let response = try await withTaskCancellationHandler(operation: {
            try await session.translate(text)
        }, onCancel: { [weak self] in
            Task { @MainActor in
                if #available(macOS 26.0, *) { self?.session.cancel() }
            }
        })
        try Task.checkCancellation()
        return response.targetText
    }
}
#endif
