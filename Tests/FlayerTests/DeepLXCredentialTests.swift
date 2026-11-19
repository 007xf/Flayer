import Foundation
import Testing
@testable import Flayer

@Suite @MainActor
struct DeepLXCredentialTests {
    @Test(arguments: ["flayer.openai-compatible.https://translation.test",
                      "translation-cache.aes256.v1",
                      "flayer.deeplx.default",
                      "flayer.deeplx.https://other.test"])
    func cliRefusesUnscopedOrMismatchedTokenAccounts(_ account: String) async {
        let store = RecordingCredentials()
        var options = cliOptions
        options["token-account"] = account
        do {
            try await BackendCLI.translate(options, deepLXCredentials: store)
            Issue.record("Expected a credential error")
        } catch let error as FlayerError {
            #expect(error.category == .translationAuth)
        } catch {
            Issue.record("Expected a credential error, got \(error)")
        }
        #expect(store.reads == 0)
    }

    @Test(arguments: [nil, "flayer.deeplx.https://translation.test"] as [String?])
    func cliAllowsAnOmittedOrMatchingTokenAccount(_ account: String?) async {
        let store = RecordingCredentials()
        var options = cliOptions
        options["token-account"] = account
        do {
            try await BackendCLI.translate(options, deepLXCredentials: store)
            Issue.record("Expected output validation to stop the translation")
        } catch SubtitleTranslationError.invalidDestination {
            #expect(store.reads == 0)
        } catch {
            Issue.record("Expected output validation, got \(error)")
        }
    }

    @Test func accountUsesTheValidatedOrigin() throws {
        let first = try #require(DeepLXConfiguration.validatedEndpoint("  HTTPS://Translation.test:443/translate  "))
        let alternatePath = try #require(DeepLXConfiguration.validatedEndpoint("https://translation.test/other"))
        let otherPort = try #require(DeepLXConfiguration.validatedEndpoint("https://translation.test:8443/translate"))
        let httpsLoopback = try #require(DeepLXConfiguration.validatedEndpoint("https://localhost/translate"))
        let httpLoopback = try #require(DeepLXConfiguration.validatedEndpoint("http://localhost/translate"))
        #expect(DeepLXConfiguration.tokenAccount(for: first) == "flayer.deeplx.https://translation.test")
        #expect(DeepLXConfiguration.tokenAccount(for: alternatePath) == DeepLXConfiguration.tokenAccount(for: first))
        #expect(DeepLXConfiguration.tokenAccount(for: otherPort) == "flayer.deeplx.https://translation.test:8443")
        #expect(DeepLXConfiguration.tokenAccount(for: httpsLoopback) != DeepLXConfiguration.tokenAccount(for: httpLoopback))
        #expect(DeepLXConfiguration.validatedEndpoint("http://translation.test/translate") == nil)
    }

    @Test func tokenFieldKeepsDraftOnlyForTheSameValidatedOrigin() throws {
        let first = "https://translation.test/translate"
        let second = "https://other.test/translate"
        let sameOrigin = "https://translation.test/other"
        let trailingSlash = sameOrigin + "/"
        let invalid = "http://translation.test/translate"
        let sentinel = UUID().uuidString
        let store = RecordingCredentials(["flayer.deeplx.default": sentinel])
        let controller = FlayerTranslationController(model: FlayerPlayerModel(), credentials: store)
        let url = try #require(DeepLXConfiguration.validatedEndpoint(first))
        let account = try #require(DeepLXConfiguration.tokenAccount(for: url))
        var input = DeepLXTokenInput(address: first, service: controller)
        #expect(input.fieldText(for: first).isEmpty)
        try controller.saveDeepLXToken(sentinel, account: account)

        input = DeepLXTokenInput(address: first, service: controller)
        #expect(input.fieldText(for: first) == OpenAICompatibleSettingsModel.storedMask)
        #expect(input.typedToken(for: first) == nil)
        input.setText(OpenAICompatibleSettingsModel.storedMask + sentinel, for: first)
        #expect(input.typedToken(for: first) == sentinel)
        #expect(input.typedToken(for: second) == nil)
        input.updateAddress(sameOrigin, service: controller)
        #expect(input.typedToken(for: sameOrigin) == sentinel)
        input.updateAddress(trailingSlash, service: controller)
        #expect(input.typedToken(for: trailingSlash) == sentinel)

        input.updateAddress(invalid, service: controller)
        #expect(input.fieldText(for: invalid).isEmpty)
        #expect(input.typedToken(for: invalid) == nil)
        input.updateAddress(first, service: controller)
        #expect(input.typedToken(for: first) == nil)
        input.setText(sentinel, for: first)

        input.updateAddress(second, service: controller)
        input.setText(sentinel, for: first)
        #expect(input.fieldText(for: second).isEmpty)
        #expect(input.typedToken(for: second) == nil)
        input.updateAddress(sameOrigin, service: controller)
        #expect(input.fieldText(for: sameOrigin) == OpenAICompatibleSettingsModel.storedMask)
        #expect(input.typedToken(for: sameOrigin) == nil)
    }

    @Test(arguments: [false, true])
    func migrationMovesTheLegacyTokenOnlyWhenTheOriginHasNoToken(_ hasExistingToken: Bool) throws {
        let account = "flayer.deeplx.https://translation.test:8443"
        let legacyToken = UUID().uuidString
        let existingToken = UUID().uuidString
        var tokens = [legacyAccount: legacyToken]
        if hasExistingToken { tokens[account] = existingToken }
        let store = RecordingCredentials(tokens)
        try withMigrationDefaults(address: "https://translation.test:8443/translate") { defaults in
            DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: store)
            let scoped = try store.token(for: account)
            let legacy = try store.token(for: legacyAccount)
            #expect(scoped == (hasExistingToken ? existingToken : legacyToken))
            #expect(legacy == nil)
            #expect(store.writes == (hasExistingToken ? 1 : 2))
        }
    }

    @Test(arguments: ["", "http://translation.test/translate"])
    func migrationDeletesTheLegacyTokenWithoutAValidEndpoint(_ address: String) throws {
        let store = RecordingCredentials([legacyAccount: UUID().uuidString])
        try withMigrationDefaults(address: address) { defaults in
            DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: store)
            let legacy = try store.token(for: legacyAccount)
            #expect(legacy == nil)
            #expect(store.writes == 1)
        }
    }

    @Test func migrationKeepsTheScopedTokenIfLegacyDeletionFails() throws {
        let token = UUID().uuidString
        let store = RecordingCredentials([legacyAccount: token])
        let credentials = FailingCredentialWrite(store: store, account: legacyAccount)
        try withMigrationDefaults(address: "https://translation.test/translate") { defaults in
            DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
            let scoped = try store.token(for: "flayer.deeplx.https://translation.test")
            let legacy = try store.token(for: legacyAccount)
            #expect(scoped == token)
            #expect(legacy == token)

            defaults.set("https://other.test/translate", forKey: endpointPreference)
            DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
            let otherOrigin = try store.token(for: "flayer.deeplx.https://other.test")
            #expect(otherOrigin == nil)
        }
    }

    @Test func migrationDeletesTheLegacyTokenIfTheOriginWriteFails() throws {
        let token = UUID().uuidString
        let store = RecordingCredentials([legacyAccount: token])
        let credentials = FailingCredentialWrite(store: store, account: "flayer.deeplx.https://translation.test")
        try withMigrationDefaults(address: "https://translation.test/translate") { defaults in
            DeepLXConfiguration.migrateLegacyToken(defaults: defaults, credentials: credentials)
            let legacy = try store.token(for: legacyAccount)
            let scoped = try store.token(for: "flayer.deeplx.https://translation.test")
            #expect(legacy == nil)
            #expect(scoped == nil)
            #expect(store.writes == 1)
        }
    }

    private let legacyAccount = "flayer.deeplx.default"
    private let endpointPreference = "flayer.translate.deeplxEndpoint"

    private func withMigrationDefaults(address: String, _ test: (UserDefaults) throws -> Void) throws {
        let suite = "flayer.deeplx.migration.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(address, forKey: endpointPreference)
        try test(defaults)
    }

    private struct FailingCredentialWrite: TranslationCredentialStoring {
        let store: RecordingCredentials
        let account: String

        func token(for account: String) throws -> String? { try store.token(for: account) }

        func setToken(_ token: String?, for account: String) throws {
            if account == self.account { throw SubtitleTranslationError.keychain(-1) }
            try store.setToken(token, for: account)
        }
    }

    // Identical paths terminate at local output validation even when the account is accepted.
    private var cliOptions: [String: String] {
        ["input": "/nonexistent/transcript.srt", "output": "/nonexistent/transcript.srt",
         "target": "ja", "engine": "deeplx", "endpoint": "https://translation.test/translate"]
    }
}
