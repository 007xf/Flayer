import Foundation

/// The one PanSou connection of a session. Opening a client revokes the one before it, so the settings page and the 网盘资源 tab of the
/// 影视 detail must share the same client: this holds it, for as long as the address and the switch stay as they were.
@MainActor @Observable final class VodPanSouConnection {
    enum Phase: Equatable { case idle, testing, signingIn, signingOut }

    private(set) var phase: Phase = .idle
    /// The last answer of the service's health check; nil while there is none for the address and switch in force.
    var health: VodPanSouHealth? { healthKey == currentKey() ? storedHealth : nil }
    private(set) var lastError: VodPanSouError? {
        didSet { errorIsFromAuthRead = false }
    }
    /// The client's local snapshot of the sign-in (E1); nil while there is none for the address and switch in force, or when reading it failed.
    var authState: VodPanSouAuthState? { authKey == currentKey() ? storedAuthState : nil }

    private struct Key: Equatable {
        let revision: Int
        let endpoint: VodPanSouEndpoint?
        let enabled: Bool
    }

    @ObservationIgnored private let preferences: @MainActor () -> FlayerPreferencesStore
    @ObservationIgnored private let vault: any VodPanSouTokenStoring
    @ObservationIgnored private let transport: any VodPanSouTransporting
    @ObservationIgnored private let writer: (any VodPanSouAuthorizedWriter)?
    @ObservationIgnored private var cached: (key: Key, client: VodPanSouClient)?
    @ObservationIgnored private var operation = 0
    private var storedHealth: VodPanSouHealth?
    @ObservationIgnored private var healthKey: Key?
    private var storedAuthState: VodPanSouAuthState?
    @ObservationIgnored private var authKey: Key?
    @ObservationIgnored private var observedKey: Key?
    /// `lastError` was set by a failed read of the local sign-in state (and not by an action), so a later good read may take it back.
    @ObservationIgnored private var errorIsFromAuthRead = false

    init(preferences: @escaping @MainActor () -> FlayerPreferencesStore, vault: any VodPanSouTokenStoring = VodPanSouKeychain(),
         transport: any VodPanSouTransporting = VodPanSouHTTP(), writer: (any VodPanSouAuthorizedWriter)? = nil) {
        self.preferences = preferences
        self.vault = vault
        self.transport = transport
        self.writer = writer
    }

    private func currentKey() -> Key {
        let store = preferences()
        return Key(revision: store.vodPanSouRevision, endpoint: store.value.vodPanSouEndpoint, enabled: store.value.allowsVod(.panSou))
    }

    /// Lets go of what belongs to an address or switch that is no longer in force: the answers, the pending operations, the phase.
    private func followKey() {
        let key = currentKey()
        guard observedKey != key else { return }
        if observedKey != nil {
            operation &+= 1
            phase = .idle
            lastError = nil
        }
        observedKey = key
    }

    /// The save entry of QuarkFS, for everything but the save itself: that goes through the client, which holds the confirmed ticket.
    var saveService: (any QuarkFSSaveServing)? { writer as? any QuarkFSSaveServing }

    /// The client of the address and switch in force; opened once per key. Throws what opening throws (`.disabled`, `.invalidEndpoint`).
    func client() throws -> VodPanSouClient {
        followKey()
        let key = currentKey()
        if let cached, cached.key == key { return cached.client }
        cached = nil
        let opened = try preferences().openVodPanSouClient(vault: vault, transport: transport, writer: writer)
        cached = (key, opened)
        return opened
    }

    /// Asks the service whether it is up and whether it wants a sign-in.
    func test() async {
        followKey()
        operation &+= 1
        let mine = operation
        let key = currentKey()
        phase = .testing
        lastError = nil
        defer { if operation == mine { phase = .idle } }
        do {
            let answer = try await client().health()
            guard operation == mine, key == currentKey() else { return }
            storedHealth = answer
            healthKey = key
            await readAuthState(key: key, operation: mine)
        } catch {
            guard operation == mine, key == currentKey() else { return }
            lastError = error as? VodPanSouError ?? .network
            // The sign-in snapshot is local and does not depend on the answer: a stored login still shows when the service is down.
            await readAuthState(key: key, operation: mine)
        }
    }

    func signIn(username: String, password: String) async throws {
        followKey()
        operation &+= 1
        let mine = operation
        let key = currentKey()
        phase = .signingIn
        lastError = nil
        defer { if operation == mine { phase = .idle } }
        do {
            try await client().login(username: username, password: password)
            if operation == mine, key == currentKey() { await readAuthState(key: key, operation: mine) }
        } catch {
            if operation == mine, key == currentKey() { lastError = error as? VodPanSouError ?? .network }
            throw error
        }
    }

    func signOut() async throws {
        followKey()
        operation &+= 1
        let mine = operation
        let key = currentKey()
        phase = .signingOut
        lastError = nil
        defer { if operation == mine { phase = .idle } }
        do {
            try await client().logout()
            if operation == mine, key == currentKey() { await readAuthState(key: key, operation: mine) }
        } catch {
            if operation == mine, key == currentKey() {
                lastError = error as? VodPanSouError ?? .network
                // A logout that failed to clear the saved login has still signed the client out locally: show what the client says.
                await readAuthState(key: key, operation: mine)
            }
            throw error
        }
    }

    /// Reads the local sign-in snapshot again (no network, no sign-in). Call it when a page appears and after a test.
    func refreshAuthState() async {
        followKey()
        let key = currentKey()
        await readAuthState(key: key, operation: operation)
    }

    /// Reads the snapshot for `key` and keeps it only when the key and the operation are still the ones in force. A failed read clears
    /// it and, unless the switch or the address is the reason (the page is not shown then) or an action error is already shown, becomes
    /// `lastError`; a good read takes back an error that an earlier failed read set.
    private func readAuthState(key: Key, operation mine: Int) async {
        let client: VodPanSouClient
        do { client = try self.client() } catch {
            guard operation == mine, key == currentKey() else { return }
            storedAuthState = nil
            authKey = key
            return
        }
        let state: VodPanSouAuthState
        do { state = try await client.authState() } catch {
            guard operation == mine, key == currentKey() else { return }
            storedAuthState = nil
            authKey = key
            let failure = error as? VodPanSouError ?? .network
            if lastError == nil, failure != .disabled {
                lastError = failure
                errorIsFromAuthRead = true
            }
            return
        }
        guard operation == mine, key == currentKey() else { return }
        storedAuthState = state
        authKey = key
        if errorIsFromAuthRead { lastError = nil }
    }
}
