import Foundation
import os

// MARK: Grants and the token endpoint

/// What a token endpoint answered. `expiresAt` is always `now + expires_in` of the answer, never a constant.
struct CloudTokenGrant: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let accessToken: String
    /// Absent when the service did not issue (or rotate) one.
    let refreshToken: String?
    let expiresAt: Date
    let scope: String?

    var description: String { "CloudTokenGrant" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `application/x-www-form-urlencoded` encoding.
enum CloudForm {
    private static let allowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }

    static func encode(_ fields: [(String, String)]) -> Data {
        Data(fields.map { escape($0.0) + "=" + escape($0.1) }.joined(separator: "&").utf8)
    }

    static func decode(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        for pair in String(decoding: data, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            func unescape(_ s: Substring) -> String { s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }
            result[unescape(parts[0])] = unescape(parts[1])
        }
        return result
    }
}

/// The OAuth token endpoint of one service and client: code exchange and refresh. No secret is ever sent for Microsoft; for Google
/// `client_secret` is sent when one is configured and left out when not (whether the live endpoint insists on it is unverified).
struct CloudTokenEndpoint: Sendable {
    let service: CloudService
    let url: URL
    let clientID: String
    let clientSecret: String?
    var timeout: TimeInterval = 30
    var clock: CloudClock = .system

    private static let maximumAnswerBytes = 256 * 1024

    func exchange(code: String, verifier: String, redirectURI: String) async throws -> CloudTokenGrant {
        // UNVERIFIED: needs a live account (whether the Google token endpoint accepts a desktop client without client_secret).
        var fields = [("client_id", clientID), ("grant_type", "authorization_code"), ("code", code),
                      ("redirect_uri", redirectURI), ("code_verifier", verifier)]
        if service == .googleDrive, let clientSecret { fields.append(("client_secret", clientSecret)) }
        return try await post(fields)
    }

    func refresh(refreshToken: String) async throws -> CloudTokenGrant {
        var fields = [("client_id", clientID), ("grant_type", "refresh_token"), ("refresh_token", refreshToken)]
        if service == .googleDrive, let clientSecret { fields.append(("client_secret", clientSecret)) }
        return try await post(fields)
    }

    private struct Answer: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let expiresIn: Double?
        let scope: String?
        let error: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in", scope, error
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            accessToken = try? c.decodeIfPresent(String.self, forKey: .accessToken)
            refreshToken = try? c.decodeIfPresent(String.self, forKey: .refreshToken)
            scope = try? c.decodeIfPresent(String.self, forKey: .scope)
            error = try? c.decodeIfPresent(String.self, forKey: .error)
            // The seconds arrive as a number; a string of digits is accepted too.
            if let number = try? c.decodeIfPresent(Double.self, forKey: .expiresIn) {
                expiresIn = number
            } else if let text = try? c.decodeIfPresent(String.self, forKey: .expiresIn) {
                expiresIn = Double(text)
            } else {
                expiresIn = nil
            }
        }
    }

    private func post(_ fields: [(String, String)]) async throws -> CloudTokenGrant {
        guard CloudHTTPClient.isHTTPAddress(url) else { throw CloudError(.rejected, service: service) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = CloudForm.encode(fields)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let transfer = BoundedHTTPTransfer(configuration: CloudHTTPClient.transferConfiguration(for: url, timeout: timeout),
                                           maximumBytes: Self.maximumAnswerBytes, errorBodyLimit: 16 * 1024,
                                           discardBodyForStatuses: [429])
        let response: BoundedHTTPTransfer.Response
        do { response = try await transfer.run(request) } catch { throw CloudError.map(transferError: error, service: service) }
        let status = response.http.statusCode
        let answer = try? JSONDecoder().decode(Answer.self, from: response.data)
        guard (200...299).contains(status) else {
            switch status {
            case 429: throw CloudError(.rateLimited, status: status, service: service)
            case 500...599: throw CloudError(.server, status: status, service: service)
            default:
                // `invalid_grant`: the code or refresh token is no longer accepted. Anything else is a refusal of this client.
                if answer?.error == "invalid_grant" { throw CloudError(.needsSignIn, status: status, service: service) }
                throw CloudError(.rejected, status: status, service: service)
            }
        }
        guard let answer, let token = answer.accessToken, !token.isEmpty, let seconds = answer.expiresIn, seconds > 0, seconds.isFinite else {
            throw CloudError(.invalidResponse, status: status, service: service)
        }
        return CloudTokenGrant(accessToken: token, refreshToken: answer.refreshToken.flatMap { $0.isEmpty ? nil : $0 },
                               expiresAt: clock.now().addingTimeInterval(seconds), scope: answer.scope)
    }
}

// MARK: The Keychain item

/// The content of the one Keychain item of an account. Nothing of it is ever logged, written to the database or the preferences.
struct CloudTokenRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var refreshToken: String
    var accessToken: String?
    var accessTokenExpiry: Date?
    var accountID: String?
    var displayName: String?
    var email: String?
    /// Set when the refresh token was refused with `invalid_grant`.
    var needsSignIn = false

    init(refreshToken: String, accessToken: String? = nil, accessTokenExpiry: Date? = nil,
         accountID: String? = nil, displayName: String? = nil, email: String? = nil, needsSignIn: Bool = false) {
        self.refreshToken = refreshToken; self.accessToken = accessToken; self.accessTokenExpiry = accessTokenExpiry
        self.accountID = accountID; self.displayName = displayName; self.email = email; self.needsSignIn = needsSignIn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        refreshToken = try c.decode(String.self, forKey: .refreshToken)
        accessToken = try? c.decodeIfPresent(String.self, forKey: .accessToken)
        accessTokenExpiry = try? c.decodeIfPresent(Date.self, forKey: .accessTokenExpiry)
        accountID = try? c.decodeIfPresent(String.self, forKey: .accountID)
        displayName = try? c.decodeIfPresent(String.self, forKey: .displayName)
        email = try? c.decodeIfPresent(String.self, forKey: .email)
        needsSignIn = ((try? c.decodeIfPresent(Bool.self, forKey: .needsSignIn)) ?? nil) ?? false
    }

    var description: String { "CloudTokenRecord" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

/// The Keychain items of the cloud accounts: service `org.flayer.cloud`, account `<provider>/<accountKey>`, this device only and
/// not synchronised (the same wrapper and the same item attributes as the subtitle credentials). Tests give it an in-memory store.
struct CloudTokenVault: Sendable {
    static let keychainService = "org.flayer.cloud"

    let store: any TranslationCredentialStoring & Sendable

    init(store: any TranslationCredentialStoring & Sendable = TranslationCredentialStore(service: CloudTokenVault.keychainService)) {
        self.store = store
    }

    static func keychainAccount(service: CloudService, accountKey: String) -> String { service.providerKey + "/" + accountKey }

    /// nil when there is no item (or its content cannot be read as a record: the account then has to sign in again).
    func load(service: CloudService, accountKey: String) throws -> CloudTokenRecord? {
        let json: String?
        do { json = try store.token(for: Self.keychainAccount(service: service, accountKey: accountKey)) }
        catch { throw CloudError(.keychain, service: service) }
        guard let json else { return nil }
        return try? CloudTokenRecord.decoder().decode(CloudTokenRecord.self, from: Data(json.utf8))
    }

    func save(_ record: CloudTokenRecord, service: CloudService, accountKey: String) throws {
        guard let data = try? CloudTokenRecord.encoder().encode(record) else { throw CloudError(.keychain, service: service) }
        do { try store.setToken(String(decoding: data, as: UTF8.self), for: Self.keychainAccount(service: service, accountKey: accountKey)) }
        catch { throw CloudError(.keychain, service: service) }
    }

    func delete(service: CloudService, accountKey: String) throws {
        do { try store.setToken(nil, for: Self.keychainAccount(service: service, accountKey: accountKey)) }
        catch { throw CloudError(.keychain, service: service) }
    }
}

// MARK: The per-account token actor

/// What the HTTP client needs from an account's tokens.
protocol CloudAccessTokenProviding: Sendable {
    /// A valid access token, refreshed first when it is about to expire.
    func accessToken() async throws -> String
    /// A valid access token after the service refused `rejected` with 401: refreshes unless another caller already did.
    func accessToken(replacing rejected: String) async throws -> String
}

/// The tokens of one account. It refreshes shortly before expiry, coalesces concurrent refreshes into one request, stores a rotated
/// refresh token before the new access token is used, and on `invalid_grant` marks the account as needing a new sign-in (every
/// later call then throws `CloudError.needsSignIn` without a request, until `adopt` stores the tokens of a new sign-in).
actor CloudTokenManager: CloudAccessTokenProviding {
    let service: CloudService
    let accountKey: String
    /// How long before expiry a token counts as expired. A token that lives shorter than this is refreshed on every call.
    static let defaultLeeway: TimeInterval = 120

    private let vault: CloudTokenVault
    private let endpoint: CloudTokenEndpoint
    private let clock: CloudClock
    private let leeway: TimeInterval
    private let onNeedsSignIn: (@Sendable () -> Void)?
    private var record: CloudTokenRecord?
    private var loaded = false
    private var removed = false
    private var generation = 0
    private var inFlight: (generation: Int, task: Task<String, Error>)?
    private let playback = OSAllocatedUnfairLock(initialState: (token: String?.none, needsSignIn: true))

    init(service: CloudService, accountKey: String, vault: CloudTokenVault, endpoint: CloudTokenEndpoint,
         clock: CloudClock = .system, leeway: TimeInterval = CloudTokenManager.defaultLeeway,
         initialRecord: CloudTokenRecord? = nil, onNeedsSignIn: (@Sendable () -> Void)? = nil) {
        self.service = service; self.accountKey = accountKey; self.vault = vault; self.endpoint = endpoint
        self.clock = clock; self.leeway = leeway; self.onNeedsSignIn = onNeedsSignIn
        if let initialRecord {
            record = initialRecord
            loaded = true
            publish(initialRecord)
        }
    }

    var needsSignIn: Bool {
        do { return try currentRecord(allowingNeedsSignIn: true).needsSignIn }
        catch { return true }
    }

    /// The synchronous playback hook attaches the last issued credential. An authenticated media 401
    /// asks the manager to replace only that rejected credential; a concurrently rotated token is retained.
    nonisolated var latestAccessToken: String? { playback.withLock { $0.token } }
    nonisolated var recordedNeedsSignIn: Bool { playback.withLock { $0.needsSignIn } }

    /// The account identity from the Keychain item.
    func identity() throws -> (accountID: String?, displayName: String?, email: String?) {
        let record = try currentRecord(allowingNeedsSignIn: true)
        return (record.accountID, record.displayName, record.email)
    }

    func accessToken() async throws -> String {
        try Task.checkCancellation()
        let record = try currentRecord()
        if let token = validToken(in: record) { return token }
        return try await refreshCoalesced()
    }

    func accessToken(replacing rejected: String) async throws -> String {
        try Task.checkCancellation()
        let record = try currentRecord()
        if let token = validToken(in: record), token != rejected { return token }
        return try await refreshCoalesced()
    }

    /// Stores the tokens of a completed sign-in (also a repeated one: they replace the old ones and clear the "sign in again" mark).
    /// An existing refresh token can be retained only for a verified match to an account still able to refresh.
    func adopt(_ grant: CloudTokenGrant, accountID: String? = nil, displayName: String? = nil, email: String? = nil,
               allowExistingRefreshToken: Bool = false) throws {
        try Task.checkCancellation()
        guard !removed else { throw CloudError(.needsSignIn, service: service) }
        let old = loaded ? record : try vault.load(service: service, accountKey: accountKey)
        let sameAccount = accountID == nil || accountID == old?.accountID
        let mayRetainRefresh = service == .googleDrive && allowExistingRefreshToken
            && accountID?.isEmpty == false && sameAccount && old?.needsSignIn == false
        guard let refresh = grant.refreshToken ?? (mayRetainRefresh ? old?.refreshToken : nil) else {
            throw CloudError(.invalidResponse, service: service)
        }
        let new = CloudTokenRecord(refreshToken: refresh, accessToken: grant.accessToken, accessTokenExpiry: grant.expiresAt,
                                   accountID: accountID ?? old?.accountID, displayName: displayName ?? (sameAccount ? old?.displayName : nil),
                                   email: email ?? (sameAccount ? old?.email : nil))
        try vault.save(new, service: service, accountKey: accountKey)
        generation += 1
        inFlight?.task.cancel(); inFlight = nil
        record = new; loaded = true
        publish(new)
    }

    /// Writes the account's identity into the Keychain item.
    func updateIdentity(accountID: String?, displayName: String?, email: String? = nil) throws {
        var record = try currentRecord(allowingNeedsSignIn: true)
        record.accountID = accountID ?? record.accountID
        record.displayName = displayName ?? record.displayName
        record.email = email ?? record.email
        try vault.save(record, service: service, accountKey: accountKey)
        self.record = record
    }

    /// Deletes the Keychain item. Later calls throw `needsSignIn`.
    func remove() throws {
        try vault.delete(service: service, accountKey: accountKey)
        deactivate()
    }

    /// Stops a manager whose client configuration changed while retaining the signed-in account for the replacement manager.
    func deactivate() {
        generation += 1
        inFlight?.task.cancel(); inFlight = nil
        removed = true; record = nil; loaded = true
        publish(nil)
    }

    // MARK: Internals

    private func validToken(in record: CloudTokenRecord) -> String? {
        guard let token = record.accessToken, !token.isEmpty, let expiry = record.accessTokenExpiry,
              expiry.timeIntervalSince(clock.now()) > leeway else { return nil }
        return token
    }

    private func currentRecord(allowingNeedsSignIn: Bool = false) throws -> CloudTokenRecord {
        if removed { throw CloudError(.needsSignIn, service: service) }
        if !loaded {
            record = try vault.load(service: service, accountKey: accountKey)
            loaded = true
            publish(record)
        }
        guard let record, allowingNeedsSignIn || !record.needsSignIn else { throw CloudError(.needsSignIn, service: service) }
        return record
    }

    private func refreshCoalesced() async throws -> String {
        let task: Task<String, Error>
        if let inFlight {
            task = inFlight.task
        } else {
            let started = generation
            task = Task { try await self.performRefresh(generation: started) }
            inFlight = (started, task)
        }
        let token = try await task.value
        try Task.checkCancellation()
        return token
    }

    private func performRefresh(generation started: Int) async throws -> String {
        defer { if inFlight?.generation == started { inFlight = nil } }
        // An adopt or removal may have run before this task started or while its request was in progress.
        guard generation == started else { return try replacementToken() }
        let previous = try currentRecord()
        let result: Result<CloudTokenGrant, Error>
        do {
            result = .success(try await endpoint.refresh(refreshToken: previous.refreshToken))
        } catch {
            result = .failure(error)
        }
        guard generation == started else { return try replacementToken() }
        let grant: CloudTokenGrant
        do { grant = try result.get() }
        catch let error as CloudError where error.category == .needsSignIn {
            markNeedsSignIn()
            throw error
        }
        var record = try currentRecord()
        // A rotated refresh token reaches the Keychain before the new access token is used.
        if let rotated = grant.refreshToken { record.refreshToken = rotated }
        record.accessToken = grant.accessToken
        record.accessTokenExpiry = grant.expiresAt
        try vault.save(record, service: service, accountKey: accountKey)
        self.record = record
        publish(record)
        return grant.accessToken
    }

    private func replacementToken() throws -> String {
        guard let token = try currentRecord().accessToken else { throw CloudError(.needsSignIn, service: service) }
        return token
    }

    private nonisolated func publish(_ record: CloudTokenRecord?) {
        playback.withLock {
            $0.needsSignIn = record == nil || record?.needsSignIn == true
            $0.token = $0.needsSignIn ? nil : record?.accessToken
        }
    }

    private func markNeedsSignIn() {
        guard var record, !record.needsSignIn else { return }
        record.needsSignIn = true
        record.accessToken = nil; record.accessTokenExpiry = nil
        try? vault.save(record, service: service, accountKey: accountKey)
        self.record = record
        publish(record)
        generation += 1
        onNeedsSignIn?()
    }
}
