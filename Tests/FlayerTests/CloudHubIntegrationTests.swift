import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@MainActor @Suite("Unified cloud drive entry, native client setup and safety", .serialized)
struct CloudHubIntegrationTests {
    let one = "00000000-0000-4000-8000-000000000001"
    let google = "9999-synthetic.apps.googleusercontent.com"

    @Test func twoClientsShareTheDriveGroupWithPikPakAndQuarkWithoutHijackingTheirActions() throws {
        let accounts = [CloudAccount(id: "a", service: .oneDrive, displayName: "Work", state: .connected),
                        CloudAccount(id: "b", service: .googleDrive, displayName: "Picked", state: .connected)]
        let ids = ["quarkfs", "webdav/pikpak-fixture", "onedrive/a", "gdrive/b"]
        let rows = ids.map { NASBrowserState.DriveRow(id: $0, title: $0, availability: .ready) }
        let groups = DriveSourceCatalog.groups(driveRows: rows, shares: [], mountedShares: [], volumes: [], servers: [])
        #expect(groups.count == 1 && groups.first?.kind == .drives)
        #expect(groups.first?.items.map(\.place) == ids.map { .drive($0) })
        #expect(ids.map { CloudHubRouting.account(forDrive: $0, in: accounts)?.service } == [nil, nil, .oneDrive, .googleDrive])
        #expect(CloudHubRouting.addMenuServices == [.oneDrive, .googleDrive])
    }

    @Test func bothNativeSheetsLayOutWithoutSignInOrCredentialReads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        let database = MediaLibrary(databaseURL: dir.appendingPathComponent("m.sqlite"), drives: RemoteDriveRegistry())
        defer { database.close() }
        let memory = InMemoryCloudCredentials(), browser = FakeCloudBrowser()
        let store = CloudAccountsStore(preferences: prefs, library: database, registry: RemoteDriveRegistry(),
                                       vault: .init(store: memory), browser: browser,
                                       readConfiguration: { .init(infoDictionary: nil, developer: $0) })
        for service in CloudHubRouting.addMenuServices {
            let view = NSHostingView(rootView: CloudHubSheet(service: service, accounts: store, preferences: prefs) {})
            view.frame = CGRect(x: 0, y: 0, width: 500, height: 350)
            view.layoutSubtreeIfNeeded()
            #expect(view.fittingSize.width >= 450 && view.fittingSize.height > 80)
        }
        #expect(store.configuredServices.isEmpty && store.signInStatus == nil)
        #expect(memory.items.isEmpty && browser.opened.isEmpty)
    }

    @Test func configuringMicrosoftKeepsAGoogleAccountAndItsActiveRegistryRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = RemoteDriveRegistry(), memory = InMemoryCloudCredentials()
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("p.json"))
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("l.sqlite"), drives: registry)
        defer { library.close() }
        let key = String(repeating: "a", count: 32)
        prefs.value.cloudDeveloper.googleClientID = google
        try prefs.setCloudAccounts([.init(service: .googleDrive, key: key)])
        let store = CloudAccountsStore(preferences: prefs, library: library, registry: registry,
                                       vault: .init(store: memory), browser: FakeCloudBrowser(),
                                       readConfiguration: { .init(infoDictionary: nil, developer: $0) })
        let existing = try #require(registry.provider(id: "gdrive/" + key) as? CloudGoogleDriveProvider)
        let revision = registry.resolutionCacheRevision
        prefs.value.cloudDeveloper.oneDriveClientID = one
        store.configurationDidChange()
        #expect(store.accounts.map(\.id) == [key])
        _ = await wait { store.configuredServices.contains(.oneDrive) }
        #expect(store.configuredServices.contains(.oneDrive))
        #expect((registry.provider(id: "gdrive/" + key) as? CloudGoogleDriveProvider) === existing)
        #expect(registry.resolutionCacheRevision == revision)
    }

    @Test func explicitInstalledFileLoadsOnlyAllowlistedDataAndRejectsWebAndOversize() throws {
        let client = try CloudHubClient.installedGoogle(Data(#"{"installed":{"client_id":"9999-synthetic.apps.googleusercontent.com","client_secret":"fixture-only","token_uri":"https://dummy.invalid/never-use"}}"#.utf8))
        #expect(client.id == google && client.googleSecret == "fixture-only")
        #expect(!String(reflecting: client).contains("fixture-only") && !String(describing: client).contains(google))
        #expect(throws: CloudHubClient.Failure.self) { try CloudHubClient.installedGoogle(Data(#"{"web":{"client_id":"9999-synthetic.apps.googleusercontent.com"}}"#.utf8)) }
        #expect(throws: CloudHubClient.Failure.self) { try CloudHubClient.installedGoogle(Data(repeating: 32, count: 65537)) }
        #expect(throws: CloudHubClient.Failure.self) { try CloudHubClient.identifier("bad.example", service: .googleDrive) }
        #expect(throws: CloudHubClient.Failure.self) { try CloudHubClient.identifier(google, service: .oneDrive) }
        let good = try CloudHubClient.identifier(one, service: .oneDrive)
        #expect(good.googleSecret == nil)
    }

    @Test func savedClientIsLocalAndItsOptionalSecretUsesOnlyTheMockVault() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("p.json"), exported = directory.appendingPathComponent("export.json")
        let prefs = FlayerPreferencesStore(fileURL: file), memory = InMemoryCloudCredentials()
        let vault = CloudHubSetupVault(store: memory)
        try prefs.saveCloudClient(.init(service: .googleDrive, id: google, googleSecret: "synthetic-secret"), vault: vault)
        let local = FlayerPreferencesStore(fileURL: file).value.cloudDeveloper
        #expect(local.googleClientID == google && local.googleClientSecret.isEmpty && local.googleSecretSlot != nil)
        #expect(CloudClientConfiguration.current(developer: local, vault: vault).googleClientSecret == "synthetic-secret")
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("synthetic-secret"))
        try prefs.export(to: exported)
        let portable = try String(contentsOf: exported, encoding: .utf8)
        #expect(!portable.contains("cloudDeveloper") && !portable.contains(google) && !portable.contains("synthetic-secret"))
        try prefs.setCloudAccounts([.init(service: .googleDrive, key: String(repeating: "a", count: 32))])
        let different = try CloudHubClient.identifier("9999-other.apps.googleusercontent.com", service: .googleDrive)
        #expect(throws: CloudHubClient.Failure.self) { try prefs.saveCloudClient(different, vault: vault) }
        #expect(prefs.value.cloudDeveloper == local && memory.items.count == 1)
        try prefs.setCloudAccounts([])
        try prefs.saveCloudClient(different, vault: vault)
        #expect(memory.items.isEmpty)
    }

    @Test func failedSaveLeavesPriorSecretAndFailedVaultWriteDoesNotPublishAnID() throws {
        let vaultMemory = InMemoryCloudCredentials(), vault = CloudHubSetupVault(store: vaultMemory)
        var local = CloudDeveloperSettings()
        let initial = CloudHubClient(service: .googleDrive, id: google, googleSecret: "old-fixture")
        try local.replacing(with: initial, vault: vault) { local = $0 }
        let original = local, before = vaultMemory.items
        let next = CloudHubClient(service: .googleDrive, id: google, googleSecret: "new-fixture")
        #expect(throws: CocoaError.self) { try local.replacing(with: next, vault: vault) { _ in throw CocoaError(.fileWriteNoPermission) } }
        #expect(vaultMemory.items == before && local == original)
        vaultMemory.failWrites = true
        var wrote = false
        #expect(throws: CloudError.self) { try local.replacing(with: next, vault: vault) { _ in wrote = true } }
        #expect(!wrote && local == original)
    }

    @Test func microsoftPublicClientAudienceIsFixedAndSharedByAuthorizationAndRefresh() throws {
        for authority in ["consumers", "organizations", "common", one] {
            let client = try CloudHubClient.identifier(one, service: .oneDrive, microsoftAuthority: authority)
            var dev = CloudDeveloperSettings()
            try dev.replacing(with: client, vault: .init(store: InMemoryCloudCredentials())) { dev = $0 }
            let conf = CloudClientConfiguration(infoDictionary: nil, developer: dev)
            #expect(conf.configuredServices == [.oneDrive] && conf.oneDriveAuthority == authority)
            let e = CloudAccountEndpoints.official.oauth(for: .oneDrive, configuration: conf)
            #expect(e.authorize.host == "login.microsoftonline.com" && e.token.host == e.authorize.host)
            #expect(e.authorize.path == "/\(authority)/oauth2/v2.0/authorize" && e.token.path == "/\(authority)/oauth2/v2.0/token")
        }
        #expect(throws: CloudHubClient.Failure.self) { try CloudHubClient.identifier(one, service: .oneDrive, microsoftAuthority: "https://unrelated.invalid") }
        #expect(CloudScopes.microsoft == "Files.Read offline_access")
        #expect(CloudScopes.google == "https://www.googleapis.com/auth/drive.file")
        #expect(CloudGooglePicker.queryItems().contains(.init(name: "allow_folder_selection", value: "true")))
    }
}
