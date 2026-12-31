import Foundation

/// A local snapshot, not proof that the server will accept a stored credential.
enum VodPanSouAuthState: Equatable, Sendable {
    case notRequired
    case signedOut
    case signedIn(expiresAt: Date?)
}

/// One owner per configured instance. Constructing the client performs no storage or network access.
actor VodPanSouClient {
    let endpoint: VodPanSouEndpoint
    private let gate: @Sendable () -> VodPanSouGate
    private let vault: any VodPanSouTokenStoring
    private let transport: any VodPanSouTransporting
    private let now: @Sendable () -> Date
    private let writer: (any VodPanSouAuthorizedWriter)?
    private var session = UUID()
    private var latestLogin: UUID?
    private var authAdvertised: Bool?
    private var locallySignedOut = false
    private var inFlight = 0
    private var recent: [TimeInterval] = []
    private struct CheckedShare: Hashable {
        let url: URL
        let extractionCode: String?
        init(_ share: VodPanSouShare) { url = share.url; extractionCode = share.extractionCode }
    }
    private var validity: [CheckedShare: (VodPanSouValidity, Date)] = [:]
    /// Shares QuarkFS opened, and until when that counts.
    private var opened: [CheckedShare: Date] = [:]
    private var pending: [UUID: (VodPanSouTransferIntent, VodPanSouShare, TimeInterval)] = [:]

    init(endpoint: VodPanSouEndpoint, gate: @escaping @Sendable () -> VodPanSouGate = { .init() },
         vault: any VodPanSouTokenStoring = VodPanSouKeychain(), transport: any VodPanSouTransporting = VodPanSouHTTP(),
         writer: (any VodPanSouAuthorizedWriter)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.endpoint = endpoint; self.gate = gate; self.vault = vault; self.transport = transport
        self.writer = writer; self.now = now
    }
    private func enabled() throws {
        guard gate().enabled else { invalidate(); throw VodPanSouError.disabled }
    }
    private func validate(_ expected: UUID) throws {
        try enabled(); try Task.checkCancellation()
        guard session == expected else { throw VodPanSouError.staleSession }
    }
    private func invalidate() {
        session = UUID(); latestLogin = nil; pending.removeAll(); validity.removeAll(); opened.removeAll()
    }
    /// Local action works with gates disabled/offline. Upstream JWT logout is stateless.
    func logout() throws {
        invalidate(); locallySignedOut = true
        do { try vault.set(nil, for: endpoint) } catch { throw VodPanSouError.credentialUnavailable }
    }
    /// Revoke pending intents/results/in-flight responses on a settings change without erasing the saved login.
    func deactivate() { invalidate() }

    /// Only an explicit health response can establish that authentication is optional.
    /// This read never probes the network, deletes a credential or invalidates an active request.
    func authState() throws -> VodPanSouAuthState {
        guard gate().enabled else { throw VodPanSouError.disabled }
        if authAdvertised == false { return .notRequired }
        guard !locallySignedOut else { return .signedOut }
        let stored: VodPanSouToken?
        do { stored = try vault.read(for: endpoint) } catch { throw VodPanSouError.credentialUnavailable }
        guard let stored else { return .signedOut }
        guard stored.headerSafe else { throw VodPanSouError.credentialUnavailable }
        let expiry = Date(timeIntervalSince1970: Double(stored.expiresAt))
        return expiry > now() ? .signedIn(expiresAt: expiry) : .signedOut
    }

    func health() async throws -> VodPanSouHealth {
        let expected = session
        let json = try await object(route: "health", payload: nil, credentials: false, limit: 64 * 1024)
        try validate(expected)
        guard json["status"] as? String == "ok" else { throw VodPanSouError.invalidResponse }
        let value = Self.jsonBool(json["auth_enabled"])
        authAdvertised = value
        return .init(authenticationEnabled: value)
    }

    func login(username: String, password: String) async throws {
        try enabled()
        guard !username.isEmpty, !password.isEmpty, username.utf8.count <= 256, password.utf8.count <= 4096,
              !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw VodPanSouError.invalidInput }
        let attempt = UUID(); latestLogin = attempt
        let json = try await object(route: "auth/login", payload: ["username": username, "password": password],
                                    credentials: false, limit: 16 * 1024)
        guard latestLogin == attempt else { throw VodPanSouError.staleSession }
        guard let bearer = json["token"] as? String, let expiration = Self.nonnegativeInteger(json["expires_at"]),
              Double(expiration) > now().timeIntervalSince1970 else { throw VodPanSouError.invalidResponse }
        let token = VodPanSouToken(bearer: bearer, expiresAt: expiration)
        guard token.headerSafe else { throw VodPanSouError.invalidResponse }
        do { try vault.set(token, for: endpoint) } catch { throw VodPanSouError.credentialUnavailable }
        invalidate(); authAdvertised = true; locallySignedOut = false
    }

    func search(title: String, filter: VodPanSouFilter = .init(), limit: Int = 50) async throws -> VodPanSouPage {
        try enabled()
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 512, (1...100).contains(limit),
              !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw VodPanSouError.invalidInput }
        let filter = try filter.normalized()
        var payload: [String: Any] = ["kw": title, "res": "merge", "cloud_types": ["quark"]]
        if !filter.include.isEmpty || !filter.exclude.isEmpty { payload["filter"] = ["include": filter.include, "exclude": filter.exclude] }
        let expected = session
        let json = try await object(route: "search", payload: payload, credentials: true, limit: 1 << 20)
        try validate(expected)
        return try VodPanSouParsing.page(json, query: title, filter: filter, limit: limit, session: session)
    }

    /// Only these visible items from this session are submitted to the configured server. No proxy, global scan or direct share requests.
    func checkVisible(_ items: [VodPanSouResult]) async throws -> [VodPanSouCheck] {
        try enabled()
        guard items.count <= 32 else { throw VodPanSouError.invalidInput }
        guard items.allSatisfy({ $0.session == session }) else { throw VodPanSouError.staleSession }
        var seen: Set<URL> = []
        let distinct = items.filter { seen.insert($0.id).inserted }
        guard !distinct.isEmpty else { return [] }
        let entries = distinct.map { item -> [String: String] in
            var row = ["disk_type":"quark", "url":item.id.absoluteString]
            row["password"] = item.share.extractionCode
            return row
        }
        let expected = session
        let checks: [VodPanSouCheck]
        do {
            let json = try await object(route: "check/links", payload: ["items":entries], credentials: true, limit: 128 * 1024)
            checks = try VodPanSouParsing.checks(json, requested: distinct.map(\.id))
        } catch let e as VodPanSouError where e == .server(404) || e == .server(405) {
            checks = distinct.map { .init(url: $0.id, state: .unsupported, checkedAt: nil, expiresAt: nil) }
        }
        try validate(expected)
        let date = now()
        validity = validity.filter { $0.value.1 > date }
        for (c, item) in zip(checks, distinct) {
            let key = CheckedShare(item.share)
            if validity.count >= 256, validity[key] == nil, let first = validity.min(by: { $0.value.1 < $1.value.1 })?.key {
                validity.removeValue(forKey: first)
            }
            // Do not keep stale invalidations indefinitely, even if the instance supplies an unreasonable expiry.
            let expires = min(c.expiresAt ?? date.addingTimeInterval(60), date.addingTimeInterval(900))
            validity[key] = (c.state, expires)
        }
        return checks
    }

    /// QuarkFS opened the share, passcode included. For two minutes that counts more than what the instance says about the link.
    func noteOpened(_ share: VodPanSouShare) {
        let date = now()
        opened = opened.filter { $0.value > date }
        opened[CheckedShare(share)] = date.addingTimeInterval(120)
    }

    private func eligibility(_ share: VodPanSouShare) throws {
        if let until = opened[CheckedShare(share)], until > now() { return }
        guard let (state, until) = validity[CheckedShare(share)], until > now() else { return }
        if state == .bad { throw VodPanSouError.invalidLink }
        if state == .locked { throw VodPanSouError.linkLocked }
    }

    func transferCapability() -> VodPanSouTransferCapability {
        guard gate().enabled else { invalidate(); return .disabled }
        return writer == nil ? .readOnly : .explicitConfirmation
    }

    /// Preparation is side-effect-free with respect to the account. `expectedTopLevelItems` is what the user saw in the share, if it was
    /// inspected: a share that has another number of items by then is not saved.
    func prepareTransfer(_ selection: VodPanSouResult, to destination: VodPanSouDestination, expectedTopLevelItems: Int? = nil) throws -> VodPanSouTransferIntent {
        try enabled()
        guard selection.session == session else { throw VodPanSouError.staleSession }
        try eligibility(selection.share)
        guard writer != nil else { throw VodPanSouError.unsupportedWrite }
        let t = now(), uptime = ProcessInfo.processInfo.systemUptime
        pending = pending.filter { $0.value.0.expiresAt > t && $0.value.2 > uptime }
        guard pending.count < 16 else { throw VodPanSouError.rateLimited }
        let ticket = VodPanSouTransferIntent(id: UUID(), shareURL: selection.id, title: selection.title,
                                             destination: destination, expectedTopLevelItems: expectedTopLevelItems,
                                             expiresAt: t.addingTimeInterval(60))
        pending[ticket.id] = (ticket, selection.share, uptime + 60)
        return ticket
    }

    /// Must be called by a separate user confirmation action; never called by search, checking, preview, selection or retries.
    /// Removes the intent before awaiting the provider, including unknown-outcome failures. Reconcile manually, never retry a write.
    func transferAfterUserConfirmation(_ ticket: VodPanSouTransferIntent, reviewedShare: URL,
                                       reviewedDestination: VodPanSouDestination) async throws -> VodPanSouSavedShare {
        try enabled()
        guard let (stored, share, deadline) = pending.removeValue(forKey: ticket.id), ProcessInfo.processInfo.systemUptime < deadline,
              (0..<60).contains(now().timeIntervalSince(stored.expiresAt.addingTimeInterval(-60))),
              ticket.shareURL == stored.shareURL, ticket.destination == stored.destination,
              ticket.expiresAt == stored.expiresAt, ticket.title == stored.title,
              ticket.expectedTopLevelItems == stored.expectedTopLevelItems,
              reviewedShare == stored.shareURL, reviewedDestination == stored.destination else {
            throw VodPanSouError.confirmationRequired
        }
        try eligibility(share)
        try Task.checkCancellation()
        guard let writer else { throw VodPanSouError.unsupportedWrite }
        let saved: VodPanSouSavedShare
        do {
            saved = try await writer.save(.init(id: stored.id, share: share, destination: stored.destination,
                                                expectedTopLevelItems: stored.expectedTopLevelItems))
        } catch let e as VodPanSouError { throw e }
        catch let e as QuarkFSSaveError where e.meansNothingWasSaved { throw e }
        // A provider throwing after dispatch does not prove that the cloud write failed.
        catch { throw VodPanSouError.writeOutcomeUnknown }
        // The list of files may be short or empty. What it names has to lie in the folder the user confirmed.
        let prefix = stored.destination.pathPrefix
        guard saved.accountID.utf8.elementsEqual(stored.destination.accountID.utf8),
              saved.destinationFolderID.utf8.elementsEqual(stored.destination.folderID.utf8),
              saved.items.allSatisfy({ $0.path != "/" && VodPanSouDestination.validPath($0.path) && $0.path.utf8.starts(with: prefix.utf8) }) else {
            throw VodPanSouError.writeOutcomeUnknown
        }
        return saved
    }

    private func object(route: String, payload: [String: Any]?, credentials: Bool, limit: Int) async throws -> [String: Any] {
        try enabled(); try Task.checkCancellation()
        let start = now(), uptime = ProcessInfo.processInfo.systemUptime
        recent.removeAll { uptime - $0 >= 60 }
        guard inFlight < 3, recent.count < 60 else { throw VodPanSouError.rateLimited }
        let generation = session
        let token: VodPanSouToken?
        if credentials && authAdvertised != false && !locallySignedOut {
            do { token = try vault.read(for: endpoint) } catch { throw VodPanSouError.credentialUnavailable }
            if let token {
                guard token.headerSafe else { throw VodPanSouError.credentialUnavailable }
                if Double(token.expiresAt) <= start.timeIntervalSince1970 {
                    invalidate(); authAdvertised = true; locallySignedOut = true
                    do { try vault.remove(token, for: endpoint) } catch { throw VodPanSouError.credentialUnavailable }
                    throw VodPanSouError.unauthenticated
                }
            } else if authAdvertised == true { throw VodPanSouError.unauthenticated }
        } else {
            if credentials && locallySignedOut && authAdvertised == true { throw VodPanSouError.unauthenticated }
            token = nil
        }
        var url = endpoint.baseURL.appendingPathComponent("api")
        for segment in route.split(separator: "/") { url.appendPathComponent(String(segment)) }
        var request = URLRequest(url: url)
        request.httpMethod = payload == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let payload {
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer " + token.bearer, forHTTPHeaderField: "Authorization") }
        inFlight += 1; recent.append(uptime)
        defer { inFlight -= 1 }
        let reply = try await transport.exchange(request, limit: limit)
        try Task.checkCancellation(); try enabled()
        guard generation == session else { throw VodPanSouError.staleSession }
        switch reply.status {
        case 200...299: break
        case 300...399: throw VodPanSouError.redirectRefused
        case 401:
            if credentials {
                invalidate(); authAdvertised = true; locallySignedOut = true
                if let token {
                    do { try vault.remove(token, for: endpoint) } catch { throw VodPanSouError.credentialUnavailable }
                }
            }
            throw VodPanSouError.unauthenticated
        case 403: throw VodPanSouError.forbidden
        case 429: throw VodPanSouError.rateLimited
        default: throw VodPanSouError.server(reply.status)
        }
        guard reply.data.count <= limit else { throw VodPanSouError.responseTooLarge }
        guard let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any] else { throw VodPanSouError.invalidResponse }
        return json
    }

    static func jsonBool(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    static func nonnegativeInteger(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = Int64(n.stringValue), i >= 0 else { return nil }
        return i
    }
}
