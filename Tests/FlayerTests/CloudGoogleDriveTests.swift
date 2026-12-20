import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Google Drive provider and picked items", .serialized)
struct CloudGoogleDriveTests {
    @MainActor private final class Fixture {
        let directory: URL
        let library: MediaLibrary
        let items: CloudPickedItemsStore
        let key = CloudRandom.accountKey()
        let manager: CloudTokenManager
        let client: CloudHTTPClient
        let clock = CloudTestClock()
        let history = CloudLockedBox(true)
        let apiBase: URL

        init(server: CloudStubServer, historyEnabled: Bool = true, timeout: TimeInterval = 5) throws {
            directory = try ArtworkTestSupport.scratchFolder("cloud-google")
            library = MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite"))
            history.set(historyEnabled)
            let recording = history
            items = CloudPickedItemsStore(library: library, recordsHistory: { recording.get() })
            apiBase = URL(string: server.address + "/drive/v3")!
            let vault = CloudTokenVault(store: InMemoryCloudCredentials())
            let endpoint = CloudTokenEndpoint(service: .googleDrive, url: URL(string: server.address + "/token")!,
                                              clientID: "stub-g", clientSecret: nil, clock: clock.clock)
            let initial = CloudTokenRecord(refreshToken: "stub-refresh-g", accessToken: "stub-access-g",
                                           accessTokenExpiry: clock.now.addingTimeInterval(3600))
            try vault.save(initial, service: .googleDrive, accountKey: key)
            manager = CloudTokenManager(service: .googleDrive, accountKey: key, vault: vault, endpoint: endpoint,
                                        clock: clock.clock, initialRecord: initial)
            client = CloudHTTPClient(service: .googleDrive, tokens: manager, clock: clock.clock, timeout: timeout)
        }

        func provider(expandsFolders: Bool = true) -> CloudGoogleDriveProvider {
            CloudGoogleDriveProvider(accountKey: key, displayName: "Google Drive", client: client, items: items,
                                    apiBase: apiBase, allowsPickedFolderChildren: expandsFolders)
        }

        func stable(fileID: String = "target-g") -> MediaSource {
            let address = CloudDriveAddress(service: .googleDrive, accountKey: key)
            let url = address.url(itemID: fileID, name: "星环战记.mp4")
            return address.stableSource(for: NetworkShareEntry(url: url, name: "星环战记.mp4", kind: .media, size: nil, modified: nil))
        }

        func close() {
            library.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private nonisolated static let targetMetadata = #"{"id":"target-g","name":"星环战记.mp4","mimeType":"video/mp4","size":"8","md5Checksum":"marker-g","modifiedTime":"2020-05-01T00:00:00Z","videoMediaMetadata":{"width":1920,"height":1080,"durationMillis":"81000"}}"#
    private nonisolated static let tokenAnswer = #"{"access_token":"stub-new-g","refresh_token":"stub-renewed-g","expires_in":3920}"#

    @Test func pickedShortcutsResolveToTheTargetAndWorkspaceFilesAreFiltered() async throws {
        let server = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/drive/v3/files/alias-g":
                return .json(#"{"id":"alias-g","name":"星环战记","mimeType":"application/vnd.google-apps.shortcut","shortcutDetails":{"targetId":"target-g","targetMimeType":"video/mp4"}}"#)
            case "/drive/v3/files/target-g": return .json(Self.targetMetadata)
            case "/drive/v3/files/doc-g":
                return .json(#"{"id":"doc-g","name":"晴空物语","mimeType":"application/vnd.google-apps.document"}"#)
            default: return .status(404)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let result = try await provider.recordPickedFiles(["alias-g", "doc-g", "alias-g"])
        #expect(result == CloudGooglePickResult(addedCount: 1, needsDirectFilePick: false))

        let rows = try await provider.list(provider.rootFolder)
        let row = try #require(rows.first)
        #expect(rows.count == 1 && row.name == "星环战记.mp4" && row.itemID == "target-g" && row.size == 8)
        #expect(await provider.listIfReady(provider.rootFolder) == rows)
        #expect(server.requests.map(\.path) == ["/drive/v3/files/alias-g", "/drive/v3/files/target-g", "/drive/v3/files/doc-g"])
        for request in server.requests {
            #expect(request.method == "GET" && request.headers["authorization"] == "Bearer stub-access-g")
            #expect(request.query == ["fields": "id,name,mimeType,size,md5Checksum,modifiedTime,videoMediaMetadata,shortcutDetails"])
        }

        let stable = try await provider.playbackSource(for: row)
        #expect(stable.headers.isEmpty && stable.url.scheme == "flayer-gdrive" && stable.driveID == provider.id)
        let playable = try await provider.resolve(stable)
        #expect(playable.url.path == "/drive/v3/files/target-g" && playable.url.query == "alt=media")
        #expect(playable.headers == ["Authorization": "Bearer stub-access-g"])
        #expect(MediaPersistence.source(playable) == nil)
        #expect(try await provider.version(of: stable) == RemoteDriveVersion(size: 8, etag: "marker-g"))
    }

    @Test func folderPickerProbeFollowsPagesAndFallsBackToDirectFilePicks() async throws {
        let server = try await CloudStubServer.start { request, _ in
            if request.path.hasPrefix("/drive/v3/files/") {
                let folderID = String(request.path.split(separator: "/").last ?? "")
                return .json(#"{"id":"\#(folderID)","name":"晴空物语","mimeType":"application/vnd.google-apps.folder"}"#)
            }
            switch request.query["q"] {
            case "'empty-g' in parents and trashed = false": return .json(#"{"files":[]}"#)
            case "'refused-g' in parents and trashed = false":
                return .json(#"{"error":{"errors":[{"reason":"insufficientFilePermissions"}]}}"#, status: 403)
            case "'quote\\'g' in parents and trashed = false":
                if request.query["pageToken"] == "next-g" {
                    return .json(#"{"files":[\#(Self.targetMetadata)]}"#)
                }
                return .json(#"{"files":[],"nextPageToken":"next-g"}"#)
            default: return .status(404)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let expanded = try await provider.recordPickedFiles(["quote'g"])
        #expect(expanded == CloudGooglePickResult(addedCount: 1, needsDirectFilePick: false))
        let missing = try await provider.recordPickedFiles(["empty-g", "refused-g"])
        #expect(missing == CloudGooglePickResult(addedCount: 0, needsDirectFilePick: true))
        #expect(missing.message?.isEmpty == false)
        let before = server.requests.filter { $0.path == "/drive/v3/files" }
        #expect(before.count == 4 && before.contains { $0.query["pageToken"] == "next-g" })
        let disabled = fixture.provider(expandsFolders: false)
        #expect(try await disabled.recordPickedFiles(["quote'g"]) == missing)
        #expect(server.requests.filter { $0.path == "/drive/v3/files" }.count == before.count)
    }

    @Test(arguments: ["throttled", "server", "timeout", "unclassified", "malformed", "repeated", "partial"])
    func failedFolderPagesPreserveTheirCauseAndNeverCommitPartialPicks(_ scenario: String) async throws {
        let server = try await CloudStubServer.start { request, _ in
            if request.path == "/drive/v3/files/folder-g" {
                return .json(#"{"id":"folder-g","name":"晴空物语","mimeType":"application/vnd.google-apps.folder"}"#)
            }
            guard request.path == "/drive/v3/files" else { return .status(404) }
            switch scenario {
            case "throttled": return .status(429, headers: ["Retry-After": "7"])
            case "server": return .status(503)
            case "timeout": return .status(408)
            case "unclassified": return .status(403)
            case "malformed": return .json(#"{"files":"wrong type"}"#)
            case "partial" where request.query["pageToken"] != nil:
                return .json(#"{"error":{"errors":[{"reason":"insufficientFilePermissions"}]}}"#, status: 403)
            default: return .json(#"{"files":[\#(Self.targetMetadata)],"nextPageToken":"same-page"}"#)
            }
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let expected: CloudError
        switch scenario {
        case "throttled": expected = CloudError(.rateLimited, status: 429, service: .googleDrive, retryAfter: 7)
        case "server": expected = CloudError(.server, status: 503, service: .googleDrive)
        case "timeout": expected = CloudError(.timeout, status: 408, service: .googleDrive)
        case "unclassified": expected = CloudError(.forbidden, status: 403, service: .googleDrive)
        case "malformed": expected = CloudError(.invalidResponse, status: 200, service: .googleDrive)
        case "partial": expected = CloudError(.forbidden, status: 403, service: .googleDrive, filePermissionDenied: true)
        default: expected = CloudError(.invalidResponse, service: .googleDrive)
        }
        let provider = fixture.provider()
        await #expect(throws: expected) { _ = try await provider.recordPickedFiles(["folder-g"]) }
        #expect(try await provider.list(provider.rootFolder).isEmpty)
        if scenario == "throttled" { #expect(fixture.clock.sleeps == [7, 7, 7]) }
    }

    @Test(arguments: ["disconnected", "deadline"])
    func transportFailuresDoNotBecomeDirectPickSuggestions(_ scenario: String) async throws {
        let socket = CloudLockedBox<CloudStubServer?>(nil)
        let server = try await CloudStubServer.start { request, _ in
            if request.path == "/drive/v3/files/folder-g" {
                var reply = CloudStubServer.Reply.json(#"{"id":"folder-g","name":"晴空物语","mimeType":"application/vnd.google-apps.folder"}"#)
                if scenario == "disconnected" { reply.beforeSend = { socket.get()?.stop() } }
                return reply
            }
            return .json(#"{"files":[]}"#, delay: 2)
        }
        socket.set(server)
        defer { socket.set(nil); server.stop() }
        let fixture = try Fixture(server: server, timeout: 0.25)
        defer { fixture.close() }
        let provider = fixture.provider()
        let expected: CloudError.Category = scenario == "deadline" ? .timeout : .network
        await #expect(throws: CloudError(expected, service: .googleDrive)) { _ = try await provider.recordPickedFiles(["folder-g"]) }
        #expect(try await provider.list(provider.rootFolder).isEmpty)
    }

    @Test func shortcutsShareOneMetadataRequestPerTargetButNeverAcrossPicks() async throws {
        let server = try await CloudStubServer.start { request, _ in
            let name = String(request.path.split(separator: "/").last ?? "")
            if name == "target-g" { return .json(Self.targetMetadata) }
            return .json(#"{"id":"\#(name)","name":"时轨之门","mimeType":"application/vnd.google-apps.shortcut","shortcutDetails":{"targetId":"target-g"}}"#)
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let ids = (0..<8).map { "alias-\($0)" } + ["target-g"]
        #expect(try await provider.recordPickedFiles(ids).addedCount == 1)
        #expect(server.requests.count == 9)
        #expect(server.requests.filter { $0.path == "/drive/v3/files/target-g" }.count == 1)
        #expect(try await provider.recordPickedFiles(["target-g"]).addedCount == 1)
        #expect(server.requests.count == 10)
    }

    @Test func googleResolveCarriesBearerAndReauthorizationReplacesItAfterRefresh() async throws {
        let server = try await CloudStubServer.start { request, _ in
            request.path == "/token" ? .json(Self.tokenAnswer) : .status(404)
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: RemoteDriveGroup("cloud-test"))
        let stable = fixture.stable()
        let old = try await registry.resolve(stable)
        #expect(registry.requiresRequestAuthorization(for: stable.url) && old.headers["Authorization"] == "Bearer stub-access-g")

        fixture.clock.advance(3601)
        _ = try await registry.resolve(stable)
        let updated = try registry.reauthorize(old, for: stable, driveID: provider.id, required: true)
        #expect(updated.headers == ["Authorization": "Bearer stub-new-g"])
        #expect(server.requests.map(\.path) == ["/token"])

        var tampered = old
        tampered.url = fixture.apiBase.appendingPathComponent("unrelated")
        #expect(throws: FlayerError.self) { _ = try registry.reauthorize(tampered, for: stable, driveID: provider.id, required: true) }
        let cacheServer = RemoteCacheHTTPServer.shared
        let cacheURL = try #require(await cacheServer.register(fileExtension: "mp4") { _, connection in connection.cancel() })
        var routed = old
        routed.url = cacheURL
        #expect(try registry.reauthorize(routed, for: stable, driveID: provider.id, required: true).headers.isEmpty)
        await cacheServer.unregister(cacheURL)
        provider.invalidate()
        #expect(!registry.owns(stable.url))
        #expect(throws: FlayerError.self) { _ = try registry.reauthorize(old, for: stable, driveID: provider.id, required: true) }
        #expect(server.requests.count == 1)
    }

    // Build the real coordinator route, including its registry authorizer and async re-resolve closure.
    // Read the registered fetcher directly so fixture errors cannot be hidden by engine fallback.
    private func readPickedRange(_ fixture: Fixture, using provider: CloudGoogleDriveProvider,
                                 resolved: MediaSource) async throws
        -> (response: RemoteRangeFetcher.Response?, bytes: Data, failure: RemoteCacheFetchError?) {
        let stable = fixture.stable()
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: RemoteDriveGroup("cloud-test"))
        let config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                       persistHistory: false, playbackRangeStorageURL: nil)
        let c = PlaybackCoordinator(configuration: config,
                                    playlist: PlaylistStore(fileURL: fixture.directory.appendingPathComponent("playlist.json"),
                                                            preferences: nil, persistHistory: false),
                                    library: fixture.library, installsCommandRuntime: false)
        c.drives = registry
        let cache = RemoteMediaCache(root: fixture.directory.appendingPathComponent("byte-cache"), blockSize: 8,
                                     minimumFreeSpace: 0, transport: .live(playerIdleTimeout: 5))
        c.remoteCache = cache
        let version = RemoteDriveVersion(size: 16, etag: "marker-g")
        let route = try #require(await c.makeRemoteCacheRoute(stable: stable, resolved: resolved, driveID: provider.id,
            requiresRequestAuth: true, engine: .mpv, web: nil, token: c.generation, prefetchedVersion: version))
        #expect(route.main.identity == RemoteCacheRouting.driveIdentity(driveID: provider.id, stable: stable.url, version: version))
        #expect(route.source.headers.isEmpty)
        let fetcher = try #require(await cache.fetcher(for: route.source.url))
        let reader = await fetcher.beginReader(upstream: route.main.upstream, refresh: route.main.refresh, persistent: false)
        var response: RemoteRangeFetcher.Response?
        var bytes = Data()
        var failure: RemoteCacheFetchError?
        do {
            response = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=10-13", range: 10..<14)
            while let chunk = try await fetcher.read(reader) { bytes.append(chunk) }
        } catch let error as RemoteCacheFetchError {
            failure = error
        } catch {
            await fetcher.endReader(reader)
            await c.releaseRemoteCacheRoute(route)?.value
            throw error
        }
        await fetcher.endReader(reader)
        await c.releaseRemoteCacheRoute(route)?.value
        return (response, bytes, failure)
    }

    @Test(arguments: ["expired", "early", "rotated-before-first-hop"])
    func byteCacheRefreshesTheActuallyRejectedGoogleTokenAndKeepsTheRange(_ scenario: String) async throws {
        let payload = Data((1...16).map { UInt8($0) })
        let server = try await CloudStubServer.start { request, _ in
            if request.path == "/token" { return .json(Self.tokenAnswer) }
            guard request.path == "/drive/v3/files/target-g", request.query == ["alt": "media"] else { return .status(404) }
            guard request.headers["authorization"] == "Bearer stub-new-g" else { return .status(401) }
            return .init(status: 206, headers: ["Content-Range": "bytes 8-15/16", "Content-Type": "video/mp4"], body: payload.subdata(in: 8..<16))
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let initial = try await provider.resolve(fixture.stable())
        fixture.clock.advance(scenario == "expired" ? 3601 : 30)
        let firstAuth: String
        if scenario == "rotated-before-first-hop" {
            try await fixture.manager.adopt(.init(accessToken: "already-rotated", refreshToken: "still-refreshable",
                                                  expiresAt: fixture.clock.now.addingTimeInterval(3600), scope: nil))
            firstAuth = "Bearer already-rotated"
        } else {
            firstAuth = "Bearer stub-access-g"
        }

        let result = try await readPickedRange(fixture, using: provider, resolved: initial)
        let response = try #require(result.response)
        #expect(response.status == 206 && response.contentRange == "bytes 10-13/16" && response.contentLength == 4)
        #expect(result.failure == nil && result.bytes == payload.subdata(in: 10..<14))
        #expect(!fixture.manager.recordedNeedsSignIn)
        let requests = server.requests
        #expect(requests.map(\.path) == ["/drive/v3/files/target-g", "/token", "/drive/v3/files/target-g"])
        let media = requests.filter { $0.path != "/token" }
        let firstRange = try #require(media.first?.headers["range"])
        #expect(["bytes=8-15", "bytes=8-"].contains(firstRange))
        #expect(media.map { $0.headers["range"] } == [firstRange, firstRange])
        #expect(media.map { $0.headers["authorization"] } == [firstAuth, "Bearer stub-new-g"])
        #expect(requests.first { $0.path == "/token" }?.headers["authorization"] == nil)
    }

    @Test(arguments: ["rejected-again", "invalid-grant", "forbidden", "gone", "redirected-rejection"])
    func credentialRecoveryIsBoundedAndConfinedToTheGoogleMediaOrigin(_ scenario: String) async throws {
        let other: CloudStubServer? = scenario == "redirected-rejection"
            ? try await CloudStubServer.start { _, _ in .status(401) } : nil
        defer { other?.stop() }
        let server = try await CloudStubServer.start { request, _ in
            if request.path == "/token" {
                return scenario == "invalid-grant" ? .json(#"{"error":"invalid_grant"}"#, status: 400) : .json(Self.tokenAnswer)
            }
            guard request.path == "/drive/v3/files/target-g", request.query == ["alt": "media"] else { return .status(404) }
            if let other { return .status(302, headers: ["Location": other.address + "/content"]) }
            return .status(scenario == "forbidden" ? 403 : scenario == "gone" ? 410 : 401)
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let stable = fixture.stable()
        let initial = try await provider.resolve(stable)
        let result = try await readPickedRange(fixture, using: provider, resolved: initial)
        #expect(result.bytes.isEmpty)
        let requests = server.requests
        let media = requests.filter { $0.path != "/token" }
        #expect(requests.filter { $0.path == "/token" }.count == (["rejected-again", "invalid-grant"].contains(scenario) ? 1 : 0))
        #expect(media.count == (scenario == "invalid-grant" ? 1 : 2))
        #expect(media.first?.headers["authorization"] == "Bearer stub-access-g")
        if scenario == "rejected-again" { #expect(media.last?.headers["authorization"] == "Bearer stub-new-g") }
        if let other {
            #expect(other.requests.count == 2 && other.requests.allSatisfy { $0.headers["authorization"] == nil })
        }
        #expect(fixture.manager.recordedNeedsSignIn == (scenario == "invalid-grant"))
        if scenario == "invalid-grant" {
            await #expect(throws: FlayerError.self) { _ = try await provider.resolve(stable) }
            #expect(server.requests.count == requests.count)
        }
    }

    @Test func simultaneousAndDelayedRejectionsOfOneCredentialCauseOneRefresh() async throws {
        let server = try await CloudStubServer.start { request, _ in
            request.path == "/token" ? .json(Self.tokenAnswer, delay: 0.1) : .status(404)
        }
        defer { server.stop() }
        let fixture = try Fixture(server: server)
        defer { fixture.close() }
        let provider = fixture.provider()
        let stable = fixture.stable()
        let initial = try await provider.resolve(stable)
        let registry = RemoteDriveRegistry()
        let group = RemoteDriveGroup("cloud-test")
        registry.setProviders([provider], for: group)
        let recover = try #require(registry.playbackRecovery(for: stable))
        async let first: Void = recover(initial.url, "Bearer stub-access-g")
        async let second: Void = recover(initial.url, "Bearer stub-access-g")
        _ = try await (first, second)
        try await recover(initial.url, "Bearer stub-access-g")
        #expect(fixture.manager.latestAccessToken == "stub-new-g" && !fixture.manager.recordedNeedsSignIn)
        #expect(server.requests.map(\.path) == ["/token"])
        registry.setProviders([], for: group)
        await #expect(throws: RemoteCacheFetchError.unauthorized) { try await recover(initial.url, "Bearer stub-new-g") }
        #expect(server.requests.count == 1)
    }

    @Test func historyOffKeepsPicksInSessionAndClearHistoryFencesInFlightPicks() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.targetMetadata) }
        defer { server.stop() }
        let fixture = try Fixture(server: server, historyEnabled: false)
        defer { fixture.close() }
        let provider = fixture.provider()
        let database = try #require(fixture.library.database)
        let prepared = try await provider.preparePickedFiles(["target-g"])
        fixture.history.set(true)
        #expect(try await provider.savePickedFiles(prepared).addedCount == 1)
        #expect(try database.scalarInt("SELECT COUNT(*) FROM cloud_item") == 0)
        #expect(try await provider.list(provider.rootFolder).map(\.name) == ["星环战记.mp4"])
        let second = MediaLibrary(databaseURL: fixture.library.databaseURL)
        #expect(try CloudPickedItemsStore(library: second, recordsHistory: { false }).items(accountKey: fixture.key).isEmpty)
        second.close()

        _ = try await provider.recordPickedFiles(["target-g"])
        #expect(try database.scalarInt("SELECT COUNT(*) FROM cloud_item") == 1)
        let stale = try await provider.preparePickedFiles(["target-g"])
        fixture.library.clearHistory()
        await #expect(throws: CancellationError.self) { _ = try await provider.savePickedFiles(stale) }
        #expect(try database.scalarInt("SELECT COUNT(*) FROM cloud_item") == 0)
        #expect(try await provider.list(provider.rootFolder).isEmpty)
    }

    @Test func cloudItemMigrationIsAdditiveAndRoundTripsWithoutChangingSchemaThree() throws {
        let directory = try ArtworkTestSupport.scratchFolder("cloud-migration")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let old = try SQLiteDatabase(path: url.path)
        try old.execute(MediaLibrary.baseSchema)
        try old.execute(MediaLibrary.v2Schema)
        try old.execute(ArtworkSchema.statements)
        try old.execute(MediaLibrary.mediaPlacementSchema)
        old.userVersion = 3
        try old.run("INSERT INTO media (path, title, resume_position) VALUES (?, ?, ?)",
                    [.text("/media/雾港的回声.mkv"), .text("雾港的回声"), .real(81)])
        #expect(!old.tableExists("cloud_item"))
        let priorRows = try old.query("SELECT * FROM media")
        old.close()

        let key = CloudRandom.accountKey()
        let secondKey = CloudRandom.accountKey()
        let item = CloudPickedItem(accountKey: key, fileID: "target-g", name: "星环战记.mp4", mimeType: "video/mp4", size: 8,
                                   version: "marker-g", addedAt: Date(timeIntervalSince1970: 1_900_000_000))
        let library = MediaLibrary(databaseURL: url)
        let database = try #require(library.database)
        #expect(database.userVersion == 3 && MediaLibrary.schemaVersion == 3 && database.tableExists("cloud_item"))
        #expect(library.lastError == nil)
        #expect(try database.query("SELECT * FROM media") == priorRows)
        let items = CloudPickedItemsStore(library: library, recordsHistory: { true })
        try items.save([item], accountKey: key, context: items.writeContext())
        let secondItem = CloudPickedItem(accountKey: secondKey, fileID: "target-g", name: "时轨之门.mp4", mimeType: "video/mp4", size: nil,
                                         version: nil, addedAt: item.addedAt)
        try items.save([secondItem], accountKey: secondKey, context: items.writeContext())
        library.close()

        // The prior schema's statements and read queries still work against the new file.
        let backwards = try SQLiteDatabase(path: url.path)
        try backwards.execute(MediaLibrary.baseSchema)
        try backwards.execute(MediaLibrary.mediaPlacementSchema)
        #expect(backwards.userVersion == 3)
        #expect(try backwards.query("SELECT * FROM media") == priorRows)
        backwards.close()

        let reopened = MediaLibrary(databaseURL: url)
        defer { reopened.close() }
        let persisted = CloudPickedItemsStore(library: reopened, recordsHistory: { true })
        #expect(try persisted.items(accountKey: key) == [item])
        #expect(try persisted.items(accountKey: secondKey) == [secondItem])
        let pending = persisted.writeContext()
        try persisted.remove(accountKey: key)
        #expect(throws: CancellationError.self) { try persisted.save([item], accountKey: key, context: pending) }
        #expect(try persisted.items(accountKey: key).isEmpty)
        #expect(try persisted.items(accountKey: secondKey) == [secondItem])
    }
}
