import Foundation
import OSLog
import Testing
@testable import Flayer

@MainActor
@Suite("Cloud accounts and privacy", .serialized)
struct CloudAccountsStoreTests {
    @MainActor private struct Fixture {
        let directory: URL
        let databaseURL: URL
        let preferencesURL: URL
        let preferences: FlayerPreferencesStore
        let library: MediaLibrary
        let registry = RemoteDriveRegistry()
        let credentials = InMemoryCloudCredentials()

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-cloud-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            preferencesURL = directory.appendingPathComponent("preferences.json")
            databaseURL = directory.appendingPathComponent("library.sqlite")
            preferences = FlayerPreferencesStore(fileURL: preferencesURL)
            library = MediaLibrary(databaseURL: databaseURL, drives: registry)
        }

        func cleanUp() {
            library.close()
            try? FileManager.default.removeItem(at: directory)
        }

        func store(server: CloudStubServer, browser: any CloudBrowserOpening) -> CloudAccountsStore {
            let url = URL(string: server.address)!
            let oauth = CloudOAuthEndpoints(authorize: url.appendingPathComponent("authorize"), token: url.appendingPathComponent("token"))
            return CloudAccountsStore(preferences: preferences, library: library, registry: registry,
                                      vault: CloudTokenVault(store: credentials), browser: browser,
                                      endpoints: .init(oneDriveOAuth: oauth, googleOAuth: oauth, oneDriveAPI: url, googleAPI: url),
                                      readConfiguration: { .init(infoDictionary: nil, developer: $0) })
        }
    }

    private nonisolated static let browsingStub = FakeCloudBrowser { url in Task { _ = await CloudTestHTTP.get(url.absoluteString) } }

    private nonisolated static func redirect(_ request: CloudStubServer.Request, code: String, picked: String? = nil) -> CloudStubServer.Reply {
        guard let redirect = request.query["redirect_uri"], let state = request.query["state"] else { return .status(400) }
        var items = [URLQueryItem(name: "state", value: state), URLQueryItem(name: "code", value: code)]
        if let picked { items.append(.init(name: "picked_file_ids", value: picked)) }
        var components = URLComponents(string: redirect)!
        components.path = "/"
        components.queryItems = items
        return .status(302, headers: ["Location": components.url!.absoluteString])
    }

    @Test func missingClientIdentifiersGateSavedAccountsAndSignInBeforeAnyRequest() async throws {
        let server = try await CloudStubServer.start { _, _ in .status(400) }
        defer { server.stop() }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let key = CloudRandom.accountKey()
        try fixture.preferences.setCloudAccounts([.init(service: .oneDrive, key: key)])
        let browser = FakeCloudBrowser()
        let store = fixture.store(server: server, browser: browser)

        #expect(store.configuredServices.isEmpty && store.accounts.isEmpty && fixture.registry.providers.isEmpty)
        for service in CloudService.allCases {
            await #expect(throws: CloudError(.notConfigured, service: service)) { _ = try await store.addAccount(service) }
        }
        #expect(browser.opened.isEmpty && server.requests.isEmpty && fixture.credentials.items.isEmpty)
    }

    @Test func removingAnAccountDeletesItsGrantRowsAndProviderAndLeavesOtherDriveGroupsAlone() async throws {
        let server = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/authorize": return Self.redirect(request, code: "picker-code-marker", picked: "file-picked")
            case "/token": return .json(CloudSignInTests.tokenAnswer)
            case "/about": return .json(#"{"user":{"permissionId":"identity-marker"}}"#)
            case "/files/file-picked": return .json(#"{"id":"file-picked","name":"晴空物语.mp4","mimeType":"video/mp4","size":"8192"}"#)
            default: return .status(404)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.preferences.value.cloudDeveloper.googleClientID = "desktop-client"
        let unrelated = IdentityDrive(address: .init(service: .oneDrive, accountKey: CloudRandom.accountKey()))
        fixture.registry.setProviders([unrelated], for: .webDAV)
        let store = fixture.store(server: server, browser: Self.browsingStub)
        let result = try await store.addAccount(.googleDrive)
        #expect(result?.addedCount == 1)
        let account = try #require(store.accounts.first)
        #expect(account.state == .connected)
        let address = CloudDriveAddress(service: .googleDrive, accountKey: account.id)
        let provider = try #require(fixture.registry.provider(id: address.driveID))
        #expect(try await provider.list(provider.rootFolder).count == 1)

        fixture.credentials.failWrites = true
        await #expect(throws: CloudError(.keychain, service: .googleDrive)) { _ = try await store.removeAccount(account) }
        #expect(fixture.registry.provider(id: address.driveID) != nil)
        #expect(try fixture.library.database?.query("SELECT * FROM cloud_item").count == 1)
        fixture.credentials.failWrites = false

        let security = try await store.removeAccount(account)
        #expect(security.scheme == "https" && security.path == "/security")
        #expect(store.accounts.isEmpty && fixture.preferences.value.cloudAccounts.isEmpty)
        #expect(fixture.credentials.items.isEmpty && fixture.registry.provider(id: address.driveID) == nil)
        #expect(fixture.registry.provider(id: unrelated.id) != nil)
        #expect(try fixture.library.database?.query("SELECT * FROM cloud_item").isEmpty == true)
        await #expect(throws: FlayerError.self) { _ = try await provider.list(provider.rootFolder) }
    }

    @Test(arguments: ["folder", "identity"])
    func pickerFailureReachesTheCallerWithoutRegisteringAnIncompleteAccount(_ failurePoint: String) async throws {
        let server = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/authorize": return Self.redirect(request, code: "picker-code-marker", picked: "folder-g")
            case "/token": return .json(CloudSignInTests.tokenAnswer)
            case "/about":
                if failurePoint == "identity" { return .status(503, headers: ["Retry-After": "9"]) }
                return .json(#"{"user":{"permissionId":"fixture-id"}}"#)
            case "/files/folder-g": return .json(#"{"id":"folder-g","name":"晴空物语","mimeType":"application/vnd.google-apps.folder"}"#)
            case "/files": return .status(503, headers: ["Retry-After": "9"])
            default: return .status(404)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.preferences.value.cloudDeveloper.googleClientID = "desktop-client"
        let store = fixture.store(server: server, browser: Self.browsingStub)
        let expected = CloudError(.server, status: 503, service: .googleDrive, retryAfter: 9)
        await #expect(throws: expected) { _ = try await store.addAccount(.googleDrive) }
        #expect(store.accounts.isEmpty && fixture.preferences.value.cloudAccounts.isEmpty)
        #expect(fixture.credentials.items.isEmpty && fixture.registry.providers.isEmpty)
        #expect(try fixture.library.database?.scalarInt("SELECT COUNT(*) FROM cloud_item") == 0)
        if failurePoint == "identity" { #expect(!server.requests.contains { $0.path.hasPrefix("/files") }) }
    }

    @Test func aRevokedGrantOffersReauthenticationAndKeepsTheStableAccountKey() async throws {
        let exchanges = CloudLockedBox(0)
        let server = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/authorize": return Self.redirect(request, code: "replacement-code-marker")
            case "/token":
                if request.form["grant_type"] == "refresh_token" { return .json(#"{"error":"invalid_grant"}"#, status: 400) }
                let number = exchanges.get() + 1
                exchanges.set(number)
                return .json(CloudTokenManagerTests.answer(access: "access-\(number)", refresh: "grant-\(number)",
                                                           expiresIn: number == 1 ? 1 : 3920))
            case "/me/drive": return .json(#"{"id":"drive-identity-marker"}"#)
            case "/me/drive/root/children": return .json(#"{"value":[]}"#)
            default: return .status(404)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.preferences.value.cloudDeveloper.oneDriveClientID = "installed-client"
        let store = fixture.store(server: server, browser: Self.browsingStub)
        try await store.addAccount(.oneDrive)
        let account = try #require(store.accounts.first)
        let address = CloudDriveAddress(service: .oneDrive, accountKey: account.id)
        let provider = try #require(fixture.registry.provider(id: address.driveID))
        let issue: RemoteDriveIssue?
        do {
            _ = try await provider.list(provider.rootFolder)
            issue = nil
        } catch let error as FlayerError {
            issue = provider.issue(for: error)
        }
        let action = try #require(issue?.action)
        #expect(action.id == CloudError.signInActionID)
        #expect(provider.availability == .needsAttention(try #require(issue)))
        try await provider.performIssueAction(action.id)
        #expect(store.accounts.map(\.id) == [account.id] && store.accounts.first?.state == .connected)
        #expect(fixture.registry.provider(id: address.driveID)?.availability == .ready)
        #expect(fixture.credentials.items.count == 1 && exchanges.get() == 2)
    }

    @Test func stableAddressesRoundTripAndUseTheExistingLibraryResumeAndHomeGrouping() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let oneDrive = IdentityDrive(address: .init(service: .oneDrive, accountKey: CloudRandom.accountKey()))
        let google = IdentityDrive(address: .init(service: .googleDrive, accountKey: CloudRandom.accountKey()))
        fixture.registry.setProviders([oneDrive, google], for: CloudAccountsStore.driveGroup)
        let inputs: [(IdentityDrive, String, String, Double)] = [
            (oneDrive, "opaque-episode-one", "星环战记 S01E01.mkv", 123),
            (oneDrive, "opaque-episode-two", "星环战记 S01E02.mkv", 234),
            (google, "opaque-second-drive", "时轨之门 (2024).mp4", 456)
        ]
        for (drive, id, name, position) in inputs {
            let url = drive.address.url(itemID: id, name: name)
            let entry = NetworkShareEntry(url: url, name: name, kind: .media, size: nil, modified: nil, itemID: id)
            let input = drive.address.stableSource(for: entry)
            let saved = try #require(MediaPersistence.source(input))
            #expect(saved.url == url && saved.driveID == drive.id && url.lastPathComponent == name)
            #expect(drive.address.itemID(of: url) == id && fixture.registry.owns(url))
            #expect(url.query == nil && url.fragment == nil && url.user == nil)
            fixture.library.noteOpened(source: saved)
            fixture.library.saveResumePosition(source: saved, seconds: position, duration: 1800)
            #expect(fixture.library.resumePosition(for: saved) == position)
        }
        let reader = HomeLibraryReader(databaseURL: fixture.databaseURL)
        defer { reader.close() }
        let rows = reader.rows()
        let model = HomeModelBuilder(acceptsRemote: { [registry = fixture.registry] in registry.owns($0) }).build(rows: rows)
        #expect(rows.count == 3 && model.allTitles.count == 2)
        let series = try #require(model.allTitles.first { $0.kind == .series })
        #expect(series.displayTitle == "星环战记")
        #expect(Set(series.items.compactMap(\.episode)) == [1, 2])
        #expect(series.resumeItem.episode == 2 && series.resumeItem.resumePosition == 234)
        let film = try #require(model.allTitles.first { $0.kind == .film })
        #expect(film.displayTitle == "时轨之门" && film.resumeItem.resumePosition == 456)

        for id in ["a/b", "a%2Fb", "a?#b", "..", "时轨之门"] {
            let url = google.address.url(itemID: id, name: "雾港的回声/?#%.mkv")
            #expect(google.address.itemID(of: url) == id && google.address.owns(url))
            #expect(url.lastPathComponent == "雾港的回声／?#%.mkv" && url.query == nil && url.fragment == nil)
            #expect(!oneDrive.address.owns(url))
        }
    }

    @Test func signInListAndOpenKeepCredentialsAndIdentityOutOfDiskAndApplicationLogs() async throws {
        let name = "private-account-label-marker"
        let email = "private-account-mail-marker" + "@" + "example.invalid"
        let remoteID = "private-account-identifier-marker"
        let code = "private-code-marker"
        let downloadPath = "/private-delivery-marker"
        let server = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/authorize": return Self.redirect(request, code: code)
            case "/token": return .json(CloudSignInTests.tokenAnswer)
            case "/me/drive": return .json(#"{"id":"\#(remoteID)","owner":{"user":{"displayName":"\#(name)","email":"\#(email)"}}}"#)
            case "/me/drive/root/children": return .json(#"{"value":[{"id":"file-film","name":"雾港的回声 (2025).mp4","size":2048,"eTag":"v-one","file":{"mimeType":"video/mp4"}}]}"#)
            case "/me/drive/items/file-film":
                let host = request.headers["host"] ?? "127.0.0.1"
                return .json(#"{"id":"file-film","name":"雾港的回声 (2025).mp4","size":2048,"eTag":"v-one","@microsoft.graph.downloadUrl":"http://\#(host)\#(downloadPath)"}"#)
            case downloadPath:
                return .init(status: 206, headers: ["Content-Range": "bytes 0-0/2048"], body: Data([0]))
            default: return .status(404)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.preferences.value.cloudDeveloper.oneDriveClientID = "installed-client"
        let logs = try OSLogStore(scope: .currentProcessIdentifier)
        let captureStart = logs.position(date: Date())
        Log.network.notice("Cloud integration log capture")
        let store = fixture.store(server: server, browser: Self.browsingStub)
        try await store.addAccount(.oneDrive)
        let account = try #require(store.accounts.first)
        #expect(account.displayName == name)
        let drive = try #require(fixture.registry.providers.first)
        let entries = try await drive.list(drive.rootFolder)
        let entry = try #require(entries.first)
        let stable = try await drive.playbackSource(for: entry)
        let defaults = TemporaryDefaults.make()
        let configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                             persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(configuration: configuration,
                                              playlist: PlaylistStore(fileURL: fixture.directory.appendingPathComponent("playlist.json"), defaults: defaults),
                                              library: fixture.library, commandDefaults: defaults, installsCommandRuntime: false)
        coordinator.drives = fixture.registry
        coordinator.scriptedEngineOpen = { _, media in
            #expect(media.headers.isEmpty && media.driveID == nil)
            #expect(media.url.absoluteString == server.address + downloadPath)
            #expect(await CloudTestHTTP.get(media.url.absoluteString) == 206)
        }
        do { try await coordinator.open(.init(source: .url(stable.url), autoplay: false, enginePreference: .avfoundation)) }
        catch {
            await coordinator.shutdown()
            throw error
        }
        await coordinator.shutdown()
        #expect(fixture.library.item(for: stable.url) != nil)
        #expect(server.requests.filter { $0.path == downloadPath }.allSatisfy { $0.headers["authorization"] == nil })

        let form = try #require(server.requests.first { $0.path == "/token" }).form
        let verifier = try #require(form["code_verifier"])
        let dataFiles = [fixture.preferencesURL, fixture.databaseURL, URL(fileURLWithPath: fixture.databaseURL.path + "-wal")]
        var captured = try dataFiles.filter { FileManager.default.fileExists(atPath: $0.path) }.map {
            String(decoding: try Data(contentsOf: $0), as: UTF8.self)
        }
        let entriesCaptured = try logs.getEntries(at: captureStart, matching: NSPredicate(format: "subsystem == %@", "app.flayer"))
            .map(\.composedMessage)
        #expect(entriesCaptured.contains("Cloud integration log capture"))
        captured.append(contentsOf: entriesCaptured)
        let prohibited = [name, email, remoteID, code, verifier, downloadPath, "stub-access-1", "stub-refresh-1"]
        for marker in prohibited.indices { #expect(captured.allSatisfy { !$0.contains(prohibited[marker]) }, "Private value \(marker) escaped") }
    }

    private struct IdentityDrive: RemoteDriveProvider {
        let address: CloudDriveAddress
        var id: String { address.driveID }
        var displayName: String { address.service.productName }
        var rootFolder: RemoteDriveFolder { address.rootFolder }
        func ownership(of url: URL) -> Int? { address.owns(url) ? 0 : nil }
        func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }
        func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { address.stableSource(for: entry) }
        func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.resourceUnavailable) }
    }
}
