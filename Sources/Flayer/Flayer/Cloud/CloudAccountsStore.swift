import Foundation
import Observation

/// The only per-account data in preferences: the provider and a randomly generated local key.
struct CloudAccountReference: Codable, Hashable, Sendable {
    let service: CloudService
    let key: String

    static func sanitized(_ references: [Self]) -> [Self] {
        var seen = Set<String>()
        let hex = Set("0123456789abcdef".utf8)
        return references.filter { reference in
            reference.key.utf8.count == 32 && reference.key.utf8.allSatisfy(hex.contains)
                && seen.insert(reference.key).inserted
        }
    }
}

enum CloudAccountState: Equatable, Sendable {
    case connected, needsSignIn, signingIn
    case failed(CloudSignInFailure)
}

struct CloudAccount: Identifiable, Equatable, Sendable {
    let id: String
    let service: CloudService
    let displayName: String
    var state: CloudAccountState
}

struct CloudSignInStatus: Equatable, Sendable {
    let service: CloudService
    let accountKey: String?
    let state: CloudAccountState
}

/// Production URLs have one definition each. Tests replace all four endpoints with loopback stubs.
struct CloudAccountEndpoints: Sendable {
    let oneDriveOAuth: CloudOAuthEndpoints
    let googleOAuth: CloudOAuthEndpoints
    let oneDriveAPI: URL
    let googleAPI: URL

    static let official = Self(oneDriveOAuth: .official(for: .oneDrive), googleOAuth: .official(for: .googleDrive),
                               oneDriveAPI: CloudOneDriveProvider.officialAPIBase, googleAPI: CloudGoogleDriveProvider.officialAPI)

    func oauth(for service: CloudService, configuration: CloudClientConfiguration) -> CloudOAuthEndpoints {
        guard service == .oneDrive else { return googleOAuth }
        // Test endpoints keep their explicit host. No client JSON or tenant text supplies a server URL.
        guard oneDriveOAuth == .official(for: .oneDrive), configuration.oneDriveAuthority != "consumers" else { return oneDriveOAuth }
        let origin = URL(string: "https://login.microsoftonline.com")!
        let base = origin.appendingPathComponent(configuration.oneDriveAuthority).appendingPathComponent("oauth2/v2.0")
        return .init(authorize: base.appendingPathComponent("authorize"), token: base.appendingPathComponent("token"))
    }
}

/// Session-owned façade for settings and drive views. A browser flow is exclusive; its state is visible while it runs.
@MainActor @Observable
final class CloudAccountsStore {
    static let driveGroup = RemoteDriveGroup("cloud")

    private(set) var configuredServices: [CloudService] = []
    private(set) var accounts: [CloudAccount] = []
    private(set) var signInStatus: CloudSignInStatus?

    @ObservationIgnored private weak var preferences: FlayerPreferencesStore?
    @ObservationIgnored private var configuration = CloudClientConfiguration()
    @ObservationIgnored private var runtimes: [String: Runtime] = [:]
    @ObservationIgnored private var active: Task<CloudGooglePickResult?, Error>?
    @ObservationIgnored private var configuring: Task<Void, Never>?
    @ObservationIgnored private var configurationRevision = 0
    @ObservationIgnored private var serviceRevisions: [CloudService: UInt64] = [:]
    @ObservationIgnored private var pendingConfigurationServices: Set<CloudService> = []
    @ObservationIgnored private var publishedRegistrations: [UUID]?
    @ObservationIgnored private var removals = Set<String>()
    @ObservationIgnored private var unregistered = Set<String>()
    private let registry: RemoteDriveRegistry
    private let vault: CloudTokenVault
    private let browser: any CloudBrowserOpening
    private let endpoints: CloudAccountEndpoints
    private let readConfiguration: (CloudDeveloperSettings) -> CloudClientConfiguration
    private let pickedItems: CloudPickedItemsStore
    private let notice: @Sendable (String) -> Void

    private struct Runtime {
        let registration = UUID()
        let manager: CloudTokenManager
        let provider: any RemoteDriveProvider

        func invalidate() {
            (provider as? CloudOneDriveProvider)?.invalidate()
            (provider as? CloudGoogleDriveProvider)?.invalidate()
        }
    }

    init(preferences: FlayerPreferencesStore, library: MediaLibrary, registry: RemoteDriveRegistry = .live,
         vault: CloudTokenVault = CloudTokenVault(), browser: any CloudBrowserOpening = SystemCloudBrowser(),
         endpoints: CloudAccountEndpoints = .official,
         readConfiguration: @escaping (CloudDeveloperSettings) -> CloudClientConfiguration = { .current(developer: $0) },
         notice: @escaping @Sendable (String) -> Void = { _ in }) {
        self.preferences = preferences
        self.registry = registry
        self.vault = vault
        self.browser = browser
        self.endpoints = endpoints
        self.readConfiguration = readConfiguration
        self.notice = notice
        pickedItems = CloudPickedItemsStore(library: library, recordsHistory: { [weak preferences] in
            preferences?.value.persistHistory == true
        })
        loadAccounts()
    }

    /// OneDrive signs in directly. Google opens the video Picker and creates the account with the returned grant.
    @discardableResult
    func addAccount(_ service: CloudService) async throws -> CloudGooglePickResult? {
        try await startSignIn(service: service, accountKey: nil)
    }

    /// Re-authorizes the same account without changing its stable drive key.
    @discardableResult
    func signInAgain(_ account: CloudAccount) async throws -> CloudGooglePickResult? {
        try await startSignIn(service: account.service, accountKey: account.id)
    }

    /// Adds selections to a Google account. A returned message can ask the user to pick the files directly.
    @discardableResult
    func pickGoogleVideos(_ account: CloudAccount) async throws -> CloudGooglePickResult? {
        guard account.service == .googleDrive else { throw CloudSignInFailure.denied }
        return try await startSignIn(service: .googleDrive, accountKey: account.id)
    }

    func cancelSignIn() { active?.cancel() }

    /// Deletes local authorization and listings. The caller can offer the returned security page to the user.
    func removeAccount(_ account: CloudAccount) async throws -> URL {
        guard let preferences, let runtime = runtimes[account.id],
              accounts.contains(where: { $0.id == account.id && $0.service == account.service }),
              removals.insert(account.id).inserted else { throw CloudSignInFailure.denied }
        defer { removals.remove(account.id) }
        if signInStatus?.accountKey == account.id, let active {
            active.cancel()
            _ = try? await active.value
        }
        try await runtime.manager.remove()
        runtime.invalidate()
        unregistered.insert(account.id)
        setState(.needsSignIn, of: account.id)
        publishProviders()
        if account.service == .googleDrive { try pickedItems.remove(accountKey: account.id) }
        try preferences.setCloudAccounts(preferences.value.cloudAccounts.filter { $0.key != account.id })
        accounts.removeAll { $0.id == account.id }
        runtimes[account.id] = nil
        unregistered.remove(account.id)
        switch account.service {
        case .oneDrive: return URL(string: "https://account.microsoft.com/security")!
        case .googleDrive: return URL(string: "https://myaccount.google.com/security")!
        }
    }

    /// Called when the device-local developer settings change. Account keys survive configuration changes.
    func configurationDidChange() {
        guard let preferences else { return }
        let next = readConfiguration(preferences.value.cloudDeveloper)
        let changed = Set(CloudService.allCases.filter { !configuration.agrees(with: next, for: $0) })
        guard !changed.isEmpty else { return }
        configuration = next
        for service in changed { serviceRevisions[service, default: 0] &+= 1 }
        pendingConfigurationServices.formUnion(changed)
        configurationRevision += 1
        let revision = configurationRevision
        let pendingSignIn = signInStatus.map { changed.contains($0.service) } == true ? active : nil
        let earlierConfiguration = configuring
        let keys = accounts.filter { changed.contains($0.service) }.map(\.id)
        let previousRuntimes = keys.compactMap { runtimes.removeValue(forKey: $0) }
        pendingSignIn?.cancel()
        for runtime in previousRuntimes { runtime.invalidate() }
        accounts.removeAll { changed.contains($0.service) }
        configuredServices = next.configuredServices.filter { !pendingConfigurationServices.contains($0) }
        publishProviders()
        configuring = Task { [weak self] in
            await earlierConfiguration?.value
            for runtime in previousRuntimes { await runtime.manager.deactivate() }
            _ = try? await pendingSignIn?.value
            guard let self, self.configurationRevision == revision else { return }
            self.configuring = nil
            let reload = self.pendingConfigurationServices
            self.pendingConfigurationServices = []
            self.loadAccounts(services: reload, using: next)
        }
    }

    private func loadAccounts(services: Set<CloudService> = Set(CloudService.allCases), using supplied: CloudClientConfiguration? = nil) {
        guard let preferences else { return }
        configuration = supplied ?? readConfiguration(preferences.value.cloudDeveloper)
        configuredServices = configuration.configuredServices
        let references = CloudAccountReference.sanitized(preferences.value.cloudAccounts)
        for reference in references where services.contains(reference.service) && configuration.isConfigured(reference.service) {
            let record = try? vault.load(service: reference.service, accountKey: reference.key)
            let manager = makeManager(reference, initialRecord: record)
            let state: CloudAccountState = record == nil || record?.needsSignIn == true ? .needsSignIn : .connected
            install(reference, manager: manager, name: record?.displayName, state: state)
        }
        let order = Dictionary(uniqueKeysWithValues: references.enumerated().map { ($0.element.key, $0.offset) })
        accounts.sort { order[$0.id, default: .max] < order[$1.id, default: .max] }
        publishProviders()
    }

    private func makeManager(_ reference: CloudAccountReference, initialRecord: CloudTokenRecord? = nil) -> CloudTokenManager {
        let service = reference.service
        let endpoint = CloudTokenEndpoint(service: service, url: endpoints.oauth(for: service, configuration: configuration).token,
                                          clientID: configuration.clientID(for: service)!,
                                          clientSecret: service == .googleDrive ? configuration.googleClientSecret : nil)
        return CloudTokenManager(service: service, accountKey: reference.key, vault: vault, endpoint: endpoint,
                                 initialRecord: initialRecord, onNeedsSignIn: { [weak self] in
            Task { @MainActor in
                guard let self, self.runtimes[reference.key]?.manager.recordedNeedsSignIn == true else { return }
                self.setState(.needsSignIn, of: reference.key)
            }
        })
    }

    private func install(_ reference: CloudAccountReference, manager: CloudTokenManager, name: String?, state: CloudAccountState) {
        let service = reference.service
        let previous = accounts.firstIndex { $0.id == reference.key }
        let others = previous.map { Array(accounts[..<$0]) } ?? accounts
        let number = others.filter { $0.service == service }.count + 1
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = CloudAccount(id: reference.key, service: service,
                                   displayName: name.flatMap { $0.isEmpty ? nil : $0 } ?? FL("账户 \(number)"), state: state)
        let driveName = service.productName + " · " + account.displayName
        let signInAgain: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CloudSignInFailure.cancelled }
            _ = try await self.startSignIn(service: reference.service, accountKey: reference.key)
        }
        let needsSignIn: @Sendable () -> Bool = { manager.recordedNeedsSignIn }
        let client = CloudHTTPClient(service: service, tokens: manager)
        let provider: any RemoteDriveProvider
        switch service {
        case .oneDrive:
            provider = CloudOneDriveProvider(accountKey: reference.key, displayName: driveName, client: client,
                                             apiBase: endpoints.oneDriveAPI, signInAgain: signInAgain,
                                             needsSignIn: needsSignIn, notice: notice)
        case .googleDrive:
            provider = CloudGoogleDriveProvider(accountKey: reference.key, displayName: driveName, client: client,
                                               items: pickedItems, apiBase: endpoints.googleAPI,
                                               needsSignIn: needsSignIn, signInAgain: signInAgain)
        }
        runtimes[reference.key]?.invalidate()
        runtimes[reference.key] = Runtime(manager: manager, provider: provider)
        if let previous { accounts[previous] = account } else { accounts.append(account) }
    }

    private func setState(_ state: CloudAccountState, of key: String?) {
        guard let index = accounts.firstIndex(where: { $0.id == key }), accounts[index].state != state else { return }
        let previous = accounts[index].state
        accounts[index].state = state
        if state == .needsSignIn || previous == .needsSignIn { registry.notifyReadinessChanged() }
    }

    private func publishProviders() {
        let active = accounts.compactMap { unregistered.contains($0.id) ? nil : runtimes[$0.id] }
        let registrations = active.map(\.registration)
        guard publishedRegistrations != registrations else { return }
        publishedRegistrations = registrations
        if active.isEmpty { registry.removeProviders(for: Self.driveGroup) }
        else { registry.setProviders(active.map(\.provider), for: Self.driveGroup) }
    }

    private func startSignIn(service: CloudService, accountKey: String?) async throws -> CloudGooglePickResult? {
        guard configuredServices.contains(service) else { throw CloudError(.notConfigured, service: service) }
        guard active == nil else { throw CloudSignInFailure.denied }
        if let accountKey {
            guard !removals.contains(accountKey), !unregistered.contains(accountKey),
                  accounts.contains(where: { $0.id == accountKey && $0.service == service }) else {
                throw CloudSignInFailure.denied
            }
        }
        let startedWith = configuration
        let revision = serviceRevisions[service, default: 0]
        signInStatus = .init(service: service, accountKey: accountKey, state: .signingIn)
        setState(.signingIn, of: accountKey)
        let task = Task { try await self.finishSignIn(service: service, accountKey: accountKey, configuration: startedWith, revision: revision) }
        active = task
        defer { active = nil }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            signInStatus = nil
            return result
        } catch {
            let reason = (error as? CloudSignInFailure) ?? (error is CancellationError ? .cancelled : .network)
            if serviceRevisions[service, default: 0] == revision {
                signInStatus = .init(service: service, accountKey: accountKey, state: .failed(reason))
                setState(runtimes[accountKey ?? ""]?.manager.recordedNeedsSignIn == true ? .needsSignIn : .failed(reason), of: accountKey)
            } else {
                signInStatus = nil
            }
            // A Picker listing error is not a declined sign-in. Keep retry intervals and sanitized categories available to callers.
            if let cloud = error as? CloudError { throw cloud }
            throw reason
        }
    }

    private func finishSignIn(service: CloudService, accountKey: String?, configuration: CloudClientConfiguration, revision: UInt64) async throws -> CloudGooglePickResult? {
        guard let preferences else { throw CloudSignInFailure.cancelled }
        let reference = CloudAccountReference(service: service, key: accountKey ?? CloudRandom.accountKey())
        let previous = accountKey.flatMap { runtimes[$0] }
        let flow = CloudSignInFlow(service: service, configuration: configuration, endpoints: endpoints.oauth(for: service, configuration: configuration), browser: browser)
        let result = try await flow.run(extraAuthorizeItems: service == .googleDrive ? CloudGooglePicker.queryItems() : [],
                                        requiresRefreshToken: previous == nil || service == .oneDrive)
        let client = CloudHTTPClient(service: service, tokens: ProvisionalAccess(grant: result.grant, service: service))
        let identity: (accountID: String?, displayName: String?, email: String?)
        var prepared: CloudPreparedGooglePick?
        switch service {
        case .oneDrive:
            let drive = try await CloudOneDriveProvider.identity(client: client, apiBase: endpoints.oneDriveAPI)
            identity = (drive.accountID, drive.displayName, nil)
        case .googleDrive:
            do { identity = try await CloudGoogleDriveProvider.accountIdentity(client: client, apiBase: endpoints.googleAPI) }
            catch let error as CloudError where error.category == .forbidden {
                // With drive.file the profile may be unavailable. Number the account; do not conflate outages with this case.
                identity = (nil, nil, nil)
            }
        }
        try Task.checkCancellation()
        var displayName = identity.displayName
        if let previous {
            let old = try await previous.manager.identity()
            // A browser can switch accounts; leave the old authorization and items alone without an identity match.
            guard let previousID = old.accountID, previousID == identity.accountID else { throw CloudSignInFailure.denied }
            displayName = displayName ?? old.displayName
        }
        let provisional = service == .googleDrive ? CloudGoogleDriveProvider(accountKey: reference.key, displayName: service.productName,
                                                                               client: client, items: pickedItems, apiBase: endpoints.googleAPI) : nil
        if let provisional { prepared = try await provisional.preparePickedFiles(result.pickedFileIDs) }
        try Task.checkCancellation()
        guard serviceRevisions[service, default: 0] == revision, !Task.isCancelled else { throw CloudSignInFailure.cancelled }
        let manager = previous?.manager ?? makeManager(reference)
        try await manager.adopt(result.grant, accountID: identity.accountID, displayName: identity.displayName,
                                email: identity.email, allowExistingRefreshToken: service == .googleDrive && previous != nil)
        do {
            let picked: CloudGooglePickResult?
            if let provisional, let prepared { picked = try await provisional.savePickedFiles(prepared) }
            else { picked = nil }
            guard serviceRevisions[service, default: 0] == revision, !Task.isCancelled else { throw CloudSignInFailure.cancelled }
            if previous == nil { try preferences.setCloudAccounts(preferences.value.cloudAccounts + [reference]) }
            install(reference, manager: manager, name: displayName, state: .connected)
            publishProviders()
            return picked
        } catch {
            if previous == nil {
                try? await manager.remove()
                if service == .googleDrive { try? pickedItems.remove(accountKey: reference.key) }
            }
            throw error
        }
    }

    private struct ProvisionalAccess: CloudAccessTokenProviding {
        let grant: CloudTokenGrant
        let service: CloudService
        func accessToken() async throws -> String { grant.accessToken }
        func accessToken(replacing rejected: String) async throws -> String { throw CloudError(.unauthorized, service: service) }
    }
}
