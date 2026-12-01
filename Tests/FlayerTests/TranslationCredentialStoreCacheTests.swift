import Foundation
import Security
import Testing
import os
@testable import Flayer

@Suite
struct TranslationCredentialStoreCacheTests {
    @Test func sequentialReadsUseOneBackendRead() throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend(value: fixture)
        let store = makeStore(backend)

        for _ in 0..<10 {
            let matches = try store.token(for: "account") == fixture
            #expect(matches)
        }
        #expect(backend.dataReads == 1)
    }

    @Test func fiftyConcurrentReadsUseOneBackendRead() {
        let fixture = UUID().uuidString
        let release = DispatchSemaphore(value: 0)
        let backend = MemoryBackend(value: fixture, firstReadGate: release)
        let store = makeStore(backend)
        // The first read stays inside the backend until the other 49 callers are waiting on it.
        store.entry(for: "account").waiterObserver = { if $0 == 49 { release.signal() } }
        let finished = DispatchGroup()
        let matches = OSAllocatedUnfairLock(initialState: 0)

        for _ in 0..<50 {
            finished.enter()
            Thread {
                if (try? store.token(for: "account")) == fixture { matches.withLock { $0 += 1 } }
                finished.leave()
            }.start()
        }
        finished.wait()
        #expect(matches.withLock { $0 } == 50)
        #expect(backend.dataReads == 1)
    }

    @Test func successfulWriteAndDeleteUpdateTheCacheWithoutReading() throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend()
        let store = makeStore(backend)

        try store.setToken(fixture, for: "account")
        let matches = try store.token(for: "account") == fixture
        #expect(matches)
        #expect(store.hasToken(for: "account"))
        try store.setToken(nil, for: "account")
        let absent = try store.token(for: "account") == nil
        #expect(absent)
        #expect(!store.hasToken(for: "account"))
        #expect(backend.dataReads == 0)
        #expect(backend.attributeReads == 0)
        #expect(backend.writes == 1)
        #expect(backend.deletes == 1)
    }

    @Test(arguments: [errSecNotAvailable, errSecInteractionNotAllowed])
    func transientErrorsAreNotCached(_ status: OSStatus) throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend(value: fixture, dataStatuses: [status])
        let store = makeStore(backend)

        expectStatus(status) { try store.token(for: "account") }
        #expect(!store.isAccessDenied(for: "account"))
        let matches = try store.token(for: "account") == fixture
        #expect(matches)
        #expect(backend.dataReads == 2)
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed])
    func denialIsTypedAndRequiresAnExplicitRetry(_ status: OSStatus) throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend(value: fixture, dataStatuses: [status])
        let store = makeStore(backend)

        expectStatus(status) { try store.token(for: "account") }
        expectStatus(status) { try store.token(for: "account") }
        #expect(store.isAccessDenied(for: "account"))
        #expect(backend.dataReads == 1)

        store.retryAfterDenial(account: "account")
        #expect(!store.isAccessDenied(for: "account"))
        let matches = try store.token(for: "account") == fixture
        #expect(matches)
        #expect(backend.dataReads == 2)
    }

    @Test func settingOrDeletingClearsDenialWithoutReadingAgain() throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend(dataStatuses: [errSecUserCanceled, errSecAuthFailed])
        let store = makeStore(backend)

        expectStatus(errSecUserCanceled) { try store.token(for: "account") }
        try store.setToken(fixture, for: "account")
        #expect(!store.isAccessDenied(for: "account"))
        let matches = try store.token(for: "account") == fixture
        #expect(matches)

        expectStatus(errSecAuthFailed) { try store.token(for: "other") }
        try store.setToken(nil, for: "other")
        #expect(!store.isAccessDenied(for: "other"))
        let absent = try store.token(for: "other") == nil
        #expect(absent)
        #expect(backend.dataReads == 2)
    }

    @Test func failedWriteInvalidatesTheCachedValueAndPresence() throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend(value: fixture, writeStatus: errSecNotAvailable)
        let store = makeStore(backend)

        _ = try store.token(for: "account")
        let differentFixture = UUID().uuidString
        expectStatus(errSecNotAvailable) { try store.setToken(differentFixture, for: "account") }
        #expect(store.hasToken(for: "account"))
        let matches = try store.token(for: "account") == fixture
        #expect(matches)
        #expect(backend.dataReads == 2)
        #expect(backend.attributeReads == 1)
    }

    @Test func missingItemIsCachedAndAWriteReplacesIt() throws {
        let fixture = UUID().uuidString
        let backend = MemoryBackend()
        let store = makeStore(backend)

        for _ in 0..<2 {
            let absent = try store.token(for: "account") == nil
            #expect(absent)
        }
        #expect(backend.dataReads == 1)
        try store.setToken(fixture, for: "account")
        let matches = try store.token(for: "account") == fixture
        #expect(matches)
        #expect(backend.dataReads == 1)
    }

    @Test func cacheIsSharedOnlyForTheSameServiceAndAccount() throws {
        let fixture = UUID().uuidString
        let firstBackend = MemoryBackend(value: fixture)
        let secondBackend = MemoryBackend()
        let first = makeStore(firstBackend)
        let second = TranslationCredentialStore(service: first.service, backend: secondBackend)
        let other = makeStore(secondBackend)

        _ = try first.token(for: "account")
        let sharesEntry = try second.token(for: "account") == fixture
        #expect(sharesEntry)
        let differentAccountIsAbsent = try second.token(for: "other") == nil
        #expect(differentAccountIsAbsent)
        let differentServiceIsAbsent = try other.token(for: "account") == nil
        #expect(differentServiceIsAbsent)
        #expect(firstBackend.dataReads == 1)
        #expect(secondBackend.dataReads == 2)
    }

    @Test func presenceReadsOnlyAttributesAndSharesConfirmedAbsence() throws {
        let presentBackend = MemoryBackend(value: UUID().uuidString)
        let absentBackend = MemoryBackend()
        let present: any TranslationCredentialStoring = makeStore(presentBackend)
        let absent: any TranslationCredentialStoring = makeStore(absentBackend)

        for _ in 0..<2 {
            #expect(present.hasToken(for: "account"))
            #expect(!absent.hasToken(for: "account"))
        }
        #expect(presentBackend.attributeReads == 1)
        #expect(absentBackend.attributeReads == 1)
        #expect(presentBackend.dataReads == 0)
        let absentValue = try absent.token(for: "account") == nil
        #expect(absentValue)
        #expect(absentBackend.dataReads == 0)
    }

    @Test func storeAndCacheEntryHaveRedactedTextAndReflection() throws {
        let fixture = UUID().uuidString
        let store = makeStore(MemoryBackend(value: fixture))
        _ = try store.token(for: "account")
        let entry = store.entry(for: "account")
        var dumped = ""
        dump(store, to: &dumped)
        dump(entry, to: &dumped)
        let forms = [String(describing: store), String(reflecting: store),
                     String(describing: entry), String(reflecting: entry), dumped]
        let containsValue = forms.contains { $0.contains(fixture) }
        #expect(!containsValue)
        #expect(Mirror(reflecting: store).children.isEmpty)
        #expect(Mirror(reflecting: entry).children.isEmpty)
    }

    @Test @MainActor func onlyAnExplicitOpenAITestClearsDenialBeforeReading() async throws {
        let backend = MemoryBackend(dataStatuses: [errSecUserCanceled, errSecAuthFailed])
        let store = makeStore(backend)
        let controller = FlayerTranslationController(model: FlayerPlayerModel(), credentials: store)
        let configuration = try OpenAICompatibleConfiguration(baseURL: "https://translation.test/v1", model: "example")
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [UnexpectedRequest.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }

        expectStatus(errSecUserCanceled) { try store.token(for: configuration.keyAccount) }
        do {
            _ = try await controller.listOpenAICompatibleModels(baseURL: "https://translation.test/v1", session: session)
            Issue.record("Expected the cached denial")
        } catch let error as FlayerError {
            #expect(error.message == FlayerTranslationController.openAICompatibleKeychainDenialMessage)
        }
        #expect(backend.dataReads == 1)
        #expect(controller.openAICompatibleKeyAccessDenied(account: configuration.keyAccount))

        let result = await controller.checkOpenAICompatibleConnection(configuration, session: session)
        guard case .failed(let failure, _) = result else { Issue.record("Expected the second denial"); return }
        #expect(failure.message == FlayerTranslationController.openAICompatibleKeychainDenialMessage)
        #expect(backend.dataReads == 2)
        expectStatus(errSecAuthFailed) { try store.token(for: configuration.keyAccount) }
        #expect(backend.dataReads == 2)
    }

    @Test @MainActor func openAISaveClearsCachedDenialAndShowsAnyNewWriteDenial() throws {
        let backend = MemoryBackend(dataStatuses: [errSecUserCanceled], writeStatus: errSecAuthFailed)
        let store = makeStore(backend)
        let controller = FlayerTranslationController(model: FlayerPlayerModel(), credentials: store)
        let model = OpenAICompatibleSettingsModel(defaults: SettingsDefaults(), keys: controller,
                                                   baseURL: "https://translation.test/v1")
        let account = try #require(model.keyAccount)
        let denialMessage = FlayerTranslationController.openAICompatibleKeychainDenialMessage

        expectStatus(errSecUserCanceled) { try store.token(for: account) }
        model.refreshKey(service: controller)
        #expect(model.keyAccessDenied)
        #expect(model.keychainDenialMessage == denialMessage)

        let implicitSave = model.commitKey(service: controller)
        #expect(!implicitSave)
        #expect(controller.openAICompatibleKeyAccessDenied(account: account))
        let explicitSave = model.commitKey(service: controller, retryAfterDenial: true)
        #expect(!explicitSave)
        #expect(!controller.openAICompatibleKeyAccessDenied(account: account))
        #expect(model.keychainDenialMessage == nil)
        #expect(backend.writes == 0)

        model.keyText = UUID().uuidString
        let failedSave = model.commitKey(service: controller, retryAfterDenial: true)
        #expect(!failedSave)
        #expect(backend.writes == 1)
        #expect(!controller.openAICompatibleKeyAccessDenied(account: account))
        #expect(model.keychainDenialMessage == denialMessage)
        #expect(model.test == .failed(denialMessage))
    }

    @Test @MainActor func theDeniedSectionShowsTheKeychainNoticeOnceAndOtherFailuresAsBefore() {
        let denial = FlayerTranslationController.openAICompatibleKeychainDenialMessage
        let denied = OpenAICompatibleSettingsModel(persists: false, baseURL: "https://translation.test/v1", keyStored: true, keyAccessDenied: true)
        #expect(denied.keychainDenialMessage == denial)
        #expect(denied.repeatsKeychainDenial(denial))
        #expect(denied.repeatsKeychainDenial(denial + " (HTTP 401)"))
        #expect(!denied.repeatsKeychainDenial(OpenAICompatibleFailure.authentication.humanMessage))
        #expect(!denied.autoLoadsModels)
        let allowed = OpenAICompatibleSettingsModel(persists: false, baseURL: "https://translation.test/v1", keyStored: true)
        #expect(allowed.keychainDenialMessage == nil)
        #expect(!allowed.repeatsKeychainDenial(denial))
    }

    @Test func absentLegacyItemFinishesMigrationAndSubsequentLaunchesDoNotRead() {
        let defaults = MigrationDefaults()
        let credentials = LegacyCredentials([])

        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        #expect(credentials.reads == 1)
        #expect(credentials.writes == 0)
        #expect(defaults.bool(forKey: "flayer.translate.didMigrateDeepLXToken"))
        #expect(!defaults.bool(forKey: "flayer.translate.didDeferDeniedDeepLXTokenMigration"))
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed])
    func deniedLegacyItemIsPreservedAndAutomaticMigrationStops(_ status: OSStatus) {
        let defaults = MigrationDefaults()
        let credentials = LegacyCredentials([status])

        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        #expect(credentials.reads == 1)
        #expect(credentials.writes == 0)
        #expect(!defaults.bool(forKey: "flayer.translate.didMigrateDeepLXToken"))
        #expect(defaults.bool(forKey: "flayer.translate.didDeferDeniedDeepLXTokenMigration"))
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed])
    func anExplicitRetryAfterADeniedLaunchRunsTheMigrationAgain(_ status: OSStatus) {
        let defaults = MigrationDefaults()
        let credentials = LegacyCredentials([status])

        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        #expect(defaults.bool(forKey: "flayer.translate.didDeferDeniedDeepLXTokenMigration"))
        DeepLXConfiguration.retryDeferredLegacyMigration(defaults: defaults, credentials: credentials)
        #expect(credentials.retries == ["flayer.deeplx.default"])
        #expect(credentials.reads == 2)
        #expect(!defaults.bool(forKey: "flayer.translate.didDeferDeniedDeepLXTokenMigration"))
        #expect(defaults.bool(forKey: "flayer.translate.didMigrateDeepLXToken"))
    }

    @Test func anExplicitRetryDeniedAgainStaysDeferredAndWithoutADenialDoesNothing() {
        let defaults = MigrationDefaults()
        let credentials = LegacyCredentials([errSecUserCanceled, errSecUserCanceled])

        DeepLXConfiguration.retryDeferredLegacyMigration(defaults: defaults, credentials: credentials)
        #expect(credentials.reads == 0)
        #expect(credentials.retries.isEmpty)

        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        DeepLXConfiguration.retryDeferredLegacyMigration(defaults: defaults, credentials: credentials)
        #expect(credentials.reads == 2)
        #expect(defaults.bool(forKey: "flayer.translate.didDeferDeniedDeepLXTokenMigration"))
        #expect(!defaults.bool(forKey: "flayer.translate.didMigrateDeepLXToken"))
    }

    @Test func lockedKeychainDoesNotPermanentlyStopLegacyMigration() {
        let defaults = MigrationDefaults()
        let credentials = LegacyCredentials([errSecInteractionNotAllowed])

        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        #expect(!defaults.bool(forKey: "flayer.translate.didMigrateDeepLXToken"))
        #expect(!defaults.bool(forKey: "flayer.translate.didDeferDeniedDeepLXTokenMigration"))
        DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
        #expect(credentials.reads == 2)
        #expect(credentials.writes == 0)
        #expect(defaults.bool(forKey: "flayer.translate.didMigrateDeepLXToken"))
    }

    private func makeStore(_ backend: MemoryBackend) -> TranslationCredentialStore {
        TranslationCredentialStore(service: "org.flayer.test." + UUID().uuidString, backend: backend)
    }

    private func expectStatus<T>(_ expected: OSStatus, _ operation: () throws -> T) {
        do {
            _ = try operation()
            Issue.record("Expected a Keychain status")
        } catch SubtitleTranslationError.keychain(let status) {
            #expect(status == expected)
        } catch {
            Issue.record("Unexpected error type")
        }
    }
}

private final class MemoryBackend: TranslationCredentialBackend {
    private struct State {
        var value: Data?
        var dataStatuses: [OSStatus]
        var dataReads = 0
        var attributeReads = 0
        var writes = 0
        var deletes = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let writeStatus: OSStatus
    private let firstReadGate: DispatchSemaphore?

    init(value: String? = nil, dataStatuses: [OSStatus] = [], writeStatus: OSStatus = errSecSuccess,
         firstReadGate: DispatchSemaphore? = nil) {
        self.firstReadGate = firstReadGate
        state = OSAllocatedUnfairLock(initialState: .init(value: value.map { Data($0.utf8) }, dataStatuses: dataStatuses))
        self.writeStatus = writeStatus
    }

    var dataReads: Int { state.withLock { $0.dataReads } }
    var attributeReads: Int { state.withLock { $0.attributeReads } }
    var writes: Int { state.withLock { $0.writes } }
    var deletes: Int { state.withLock { $0.deletes } }

    func readData(service: String, account: String) -> (OSStatus, Data?) {
        let (result, hold) = state.withLock { state -> ((OSStatus, Data?), Bool) in
            state.dataReads += 1
            let hold = state.dataReads == 1 && firstReadGate != nil
            if !state.dataStatuses.isEmpty { return ((state.dataStatuses.removeFirst(), nil), hold) }
            return ((state.value == nil ? errSecItemNotFound : errSecSuccess, state.value), hold)
        }
        // The timeout is only a safety net so a broken single-flight fails the test instead of hanging it.
        if hold { _ = firstReadGate?.wait(timeout: .now() + 30) }
        return result
    }

    func readAttributes(service: String, account: String) -> OSStatus {
        state.withLock { state in
            state.attributeReads += 1
            return state.value == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    func write(_ data: Data, service: String, account: String) -> OSStatus {
        state.withLock { state in
            state.writes += 1
            if writeStatus == errSecSuccess { state.value = data }
            return writeStatus
        }
    }

    func delete(service: String, account: String) -> OSStatus {
        state.withLock { state in
            state.deletes += 1
            guard state.value != nil else { return errSecItemNotFound }
            state.value = nil
            return errSecSuccess
        }
    }
}

private final class UnexpectedRequest: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Issue.record("Keychain denial must stop the request")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

private struct SettingsDefaults: OpenAICompatibleSettingsDefaults {
    func string(forKey key: String) -> String? { nil }
    func set(_ value: Any?, forKey key: String) {}
}

private final class MigrationDefaults: DeepLXTokenMigrationPreferences {
    private var values: [String: Bool] = [:]
    func bool(forKey key: String) -> Bool { values[key] ?? false }
    func string(forKey key: String) -> String? { nil }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}

private final class LegacyCredentials: TranslationCredentialStoring {
    private var statuses: [OSStatus]
    private(set) var reads = 0
    private(set) var writes = 0
    private(set) var retries: [String] = []

    init(_ statuses: [OSStatus]) { self.statuses = statuses }

    func retryAfterDenial(account: String) { retries.append(account) }

    func token(for account: String) throws -> String? {
        reads += 1
        if !statuses.isEmpty { throw SubtitleTranslationError.keychain(statuses.removeFirst()) }
        return nil
    }

    func setToken(_ token: String?, for account: String) throws { writes += 1 }
}
