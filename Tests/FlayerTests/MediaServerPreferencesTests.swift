import Foundation
import Testing
@testable import Flayer

@MainActor @Suite struct MediaServerPreferencesTests {
    private static func makeAccount(_ address: String = "https://media.example", serverID: String = "server01") -> MediaServerAccount {
        MediaServerAccount(kind: .jellyfin, name: "Media", baseURL: URL(string: address)!,
                           userName: "viewer", userID: "user01", serverID: serverID)
    }

    private func importFile(_ imported: FlayerPreferences, over current: FlayerPreferences,
                            tokens: any MediaServerTokenStoring) throws -> FlayerPreferencesStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MediaServerPreferences-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let preferencesURL = root.appendingPathComponent("preferences.json")
        try JSONEncoder().encode(current).write(to: preferencesURL)
        let store = FlayerPreferencesStore(fileURL: preferencesURL, mediaServerTokens: tokens, endMediaServerSession: { _, _, _ in })
        let importedURL = root.appendingPathComponent("import.json")
        try JSONEncoder().encode(imported).write(to: importedURL)
        try store.importFile(importedURL)
        return store
    }

    @Test func portableImportKeepsExistingBindingsAndLocalProxy() throws {
        let existing = Self.makeAccount()
        var equivalent = existing
        equivalent.id = UUID()
        equivalent.baseURL = URL(string: "https://MEDIA.example:443/jellyfin/")!
        var duplicate = equivalent
        duplicate.id = UUID()
        duplicate.baseURL = URL(string: "https://duplicate.example")!
        let publicHTTP = Self.makeAccount("http://media.example", serverID: "cleartext")
        let validNew = Self.makeAccount("https://new.example/", serverID: "newServer")
        var current = FlayerPreferences()
        current.mediaServers = [existing]
        current.httpProxy = "http://localhost:8080"
        var imported = FlayerPreferences()
        imported.mediaServers = [publicHTTP, equivalent, validNew, duplicate]
        imported.httpProxy = "http://proxy.example:8080"
        let tokens = MemoryMediaServerTokenStore([existing.keychainAccount: MockMediaServer.token,
                                                 validNew.keychainAccount: MockMediaServer.token])

        let store = try importFile(imported, over: current, tokens: tokens)

        #expect(store.value.httpProxy == current.httpProxy)
        #expect(store.value.mediaServers == [existing])
        #expect(tokens.all == [existing.keychainAccount: MockMediaServer.token, validNew.keychainAccount: MockMediaServer.token])
        let sanitized = MediaServerAccount.sanitizedForImport(imported.mediaServers)
        #expect(sanitized.map(\.keychainAccount) == [existing.keychainAccount, validNew.keychainAccount])
    }

    @Test func malformedServerEntryDoesNotDiscardValidAccounts() throws {
        let account = Self.makeAccount()
        let entry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(account))
        let data = try JSONSerialization.data(withJSONObject: ["mediaServers": ["invalid", entry]])
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)

        #expect(decoded.mediaServers == [account])
    }

    @Test func savedLegacyAddressesSurviveDecodeAndSave() throws {
        let accounts = [Self.makeAccount("http://media.example.org:8096/jellyfin/", serverID: "public"),
                        Self.makeAccount("http://nas:8096", serverID: "nas"),
                        Self.makeAccount("http://[fe80::1%25en0]:8096", serverID: "ipv6")]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MediaServerPreferences-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var preferences = FlayerPreferences()
        preferences.mediaServers = accounts
        let preferencesURL = root.appendingPathComponent("preferences.json")
        try JSONEncoder().encode(preferences).write(to: preferencesURL)
        let store = FlayerPreferencesStore(fileURL: preferencesURL, mediaServerTokens: MemoryMediaServerTokenStore([:]))

        #expect(store.value.mediaServers == accounts)
        store.value.mediaServerReportProgress = false
        let saved = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: preferencesURL))
        #expect(saved.mediaServerReportProgress == false)
        #expect(saved.mediaServers == accounts)
        #expect(saved.mediaServers.map(\.baseURL.absoluteString) == accounts.map(\.baseURL.absoluteString))
    }

    @Test func portableImportDoesNotReconfigureExistingLocalAccounts() throws {
        let publicHTTP = Self.makeAccount("http://media.example.org:8096/jellyfin/", serverID: "public")
        let local = Self.makeAccount("http://nas:8096", serverID: "nas")
        var preferences = FlayerPreferences()
        preferences.mediaServers = [publicHTTP, local]
        let tokens = MemoryMediaServerTokenStore([publicHTTP.keychainAccount: MockMediaServer.token,
                                                 local.keychainAccount: MockMediaServer.token])

        let store = try importFile(preferences, over: preferences, tokens: tokens)

        #expect(store.value.mediaServers == [publicHTTP, local])
        #expect(tokens.all == [publicHTTP.keychainAccount: MockMediaServer.token, local.keychainAccount: MockMediaServer.token])
        #expect(MediaServerAccount.sanitizedForImport(preferences.mediaServers) == [local])
    }

    @Test(arguments: ["http:///library", "http://user:pw@host", "http://nas?query=value"])
    func invalidStoredAddressIsDiscarded(_ address: String) throws {
        let valid = Self.makeAccount()
        var preferences = FlayerPreferences()
        preferences.mediaServers = [Self.makeAccount(address, serverID: "invalid"), valid]

        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(preferences))

        #expect(decoded.mediaServers == [valid])
    }

    enum IdentityChange: CaseIterable { case scheme, host, port, userName, keychainAccount }

    @Test(arguments: IdentityChange.allCases)
    func portableImportCannotReplaceBindingAndExplicitReconciliationStillClearsChangedBinding(_ change: IdentityChange) throws {
        let original = Self.makeAccount("https://nas.local")
        var replacement = original
        switch change {
        case .scheme: replacement.baseURL = URL(string: "http://nas.local")!
        case .host: replacement.baseURL = URL(string: "https://another.local")!
        case .port: replacement.baseURL = URL(string: "https://nas.local:8443")!
        case .userName: replacement.userName = "another-viewer"
        case .keychainAccount: replacement.userID = "user02"
        }
        var current = FlayerPreferences()
        current.mediaServers = [original]
        var imported = FlayerPreferences()
        imported.mediaServers = [replacement]
        let tokens = MemoryMediaServerTokenStore([original.keychainAccount: MockMediaServer.token])

        let store = try importFile(imported, over: current, tokens: tokens)

        #expect(store.value.mediaServers == [original])
        #expect(tokens.all == [original.keychainAccount: MockMediaServer.token])
        let explicit = FlayerPreferencesStore.reconcileMediaServerTokens(old: [original], new: [replacement], tokens: tokens, deviceID: "", endSession: { _, _, _ in })
        #expect(explicit.servers == [replacement] && tokens.all.isEmpty)
    }

    @Test func portableImportDoesNotAttemptToRemoveLocalBindings() throws {
        let original = Self.makeAccount()
        var replacement = original
        replacement.baseURL = URL(string: "https://new.example")!
        var current = FlayerPreferences()
        current.mediaServers = [original]
        var imported = FlayerPreferences()
        imported.mediaServers = [replacement]

        let store = try importFile(imported, over: current, tokens: UndeletableMediaServerTokenStore(MockMediaServer.token))

        #expect(store.value.mediaServers == [original])
        #expect(store.lastApplyError == nil)
        let explicit = FlayerPreferencesStore.reconcileMediaServerTokens(old: [original], new: [replacement], tokens: UndeletableMediaServerTokenStore(MockMediaServer.token), deviceID: "", endSession: { _, _, _ in })
        #expect(explicit.failures == 1 && explicit.servers == [original])
    }

    @Test func mediaServerAddressUsesTheWebDAVTransportPolicy() throws {
        #expect(throws: FlayerError.self) { try MediaServerAccount.validatedBaseURL("http://media.example/jellyfin") }
        #expect(try MediaServerAccount.validatedBaseURL("media.example/jellyfin/").absoluteString == "https://media.example/jellyfin")
        #expect(try MediaServerAccount.validatedBaseURL("http://127.0.0.1:8096").absoluteString == "http://127.0.0.1:8096")
        #expect(try MediaServerAccount.validatedBaseURL("http://192.168.1.20:8096").absoluteString == "http://192.168.1.20:8096")
        #expect(try MediaServerAccount.validatedBaseURL("nas.local:8096").absoluteString == "http://nas.local:8096")
    }

    @Test(arguments: ["127.0.0.0", "127.255.255.255", "172.16.0.0", "172.31.255.255", "nas", "nas.local", "nas.lan",
                      "nas.home.arpa", "nas.internal", "nas.localhost"])
    func localHostNamesAndIPv4AddressesDefaultToHTTP(_ host: String) throws {
        #expect(FlayerWebDAVServer.isLocalHost(host))
        #expect(try MediaServerAccount.validatedBaseURL("\(host):8096").absoluteString == "http://\(host):8096")
    }

    @Test(arguments: ["::1", "[::1]", "0:0:0:0:0:0:0:1", "fc00::1", "[fdff::1]", "fe80::1", "[febf::1]",
                      "fe80::1%en0", "[fe80::1%en0]", "[fe80::1%25en0]"])
    func localIPv6HostsDefaultToHTTP(_ host: String) throws {
        #expect(FlayerWebDAVServer.isLocalHost(host))
        #expect(try MediaServerAccount.validatedBaseURL(host).scheme == "http")
    }

    @Test(arguments: ["10.evil.com", "192.168.1.1.evil.com", "172.15.255.255", "172.32.0.0", "126.255.255.255", "128.0.0.0",
                      "nas.example.com", "fe80.example.com", "nas.home.arpa.example.com", "0127.0.0.1", "127.1", "0x7f000001",
                      "2130706433", "[::]", "[::ffff:127.0.0.1]", "[fbff::1]", "[fe00::1]", "[fe7f::1]", "[fec0::1]", "[2001:db8::1%25en0]"])
    func publicAddressesAndIPv4LookalikesMustUseHTTPS(_ host: String) throws {
        #expect(!FlayerWebDAVServer.isLocalHost(host))
        #expect(throws: FlayerError.self) { _ = try MediaServerAccount.validatedBaseURL("http://\(host)") }
    }

    @Test func localHTTPAddressRejectsUserInfo() {
        #expect(throws: FlayerError.self) { _ = try MediaServerAccount.validatedBaseURL("http://user:pw@host") }
    }
}
