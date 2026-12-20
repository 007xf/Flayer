import Foundation
import Security
import Testing
import os
@testable import Flayer

/// No system applications, network, or Keychain: only injected recorders.
private final class SubtitleAccountProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = (URLRequest) throws -> (Int, Data)
    nonisolated(unsafe) static var respond: Handler?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let respond = Self.respond else {
                Issue.record("Unexpected subtitle request")
                throw URLError(.badURL)
            }
            let (status, data) = try respond(request)
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}

    static func payload(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), bytes = [UInt8](repeating: 0, count: 512)
        while stream.hasBytesAvailable {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            result.append(bytes, count: count)
        }
        return result
    }
}

private final class SubtitleAccountMemory: TranslationCredentialBackend {
    private let items = OSAllocatedUnfairLock(initialState: [String: Data]())
    let denyWrite = OSAllocatedUnfairLock(initialState: false)
    func readData(service: String, account: String) -> (OSStatus, Data?) {
        let data = items.withLock { $0[account] }
        return (data == nil ? errSecItemNotFound : errSecSuccess, data)
    }
    func readAttributes(service: String, account: String) -> OSStatus {
        readData(service: service, account: account).0
    }
    func write(_ data: Data, service: String, account: String) -> OSStatus {
        guard !denyWrite.withLock({ $0 }) else { return errSecNotAvailable }
        items.withLock { $0[account] = data }
        return errSecSuccess
    }
    func delete(service: String, account: String) -> OSStatus {
        guard !denyWrite.withLock({ $0 }) else { return errSecNotAvailable }
        items.withLock { $0[account] = nil }
        return errSecSuccess
    }
    func matches(_ expected: [String: String]) -> Bool {
        items.withLock { $0 == expected.mapValues { Data($0.utf8) } }
    }
}

@Suite("Backend requests R3 / R6", .serialized)
struct BackendRequestsHandoffSubtitlesTests {
    private typealias Cloud = HandoffArrivalWatcherTests
    private typealias Fixture = HandoffCoordinatorTests.Fixture
    private typealias REST = OpenSubtitlesRESTError
    private typealias HTTP = SubtitleAccountProtocol

    @MainActor private func enable(_ store: FlayerPreferencesStore) {
        store.value.vodEnabled = true
        store.value.setVodOptIn(.panSou, to: true)
    }
    private func share(_ id: String) throws -> VodPanSouShare {
        try #require(VodPanSouShare("https://\(HandoffRecogniser.shareHost)/s/\(id)", extractionCode: "aB12"))
    }

    @Test @MainActor func confirmedIDsResolveBeforeCallbackAndNeverAutoClaimAnArrival() async throws {
        let f = try Fixture(); defer { f.remove() }
        let s = try Cloud.Setup(history: false); defer { s.remove() }
        enable(f.store); enable(s.store)
        let coordinator = f.coordinator, watcher = s.watcher
        watcher.setCloudFolder(Cloud.cloudFolder)
        coordinator.didHandOff = { _, _ in _ = watcher.beginCloudWatch() }
        var observed: [[UUID]] = []
        let register: @MainActor ([UUID]) -> Void = watcher.registerPanSouRequests
        coordinator.didHandOffPanSou = { [weak coordinator] ids in
            observed.append(ids)
            for id in ids {
                guard case .handedOff? = coordinator?.outcome(for: id) else {
                    Issue.record("IDs must resolve during the success callback"); return
                }
            }
            register(ids)
        }
        let first = try coordinator.submitPanSou(share("MirrorCloudA"))
        let second = try coordinator.submitPanSou(share("MirrorCloudB"))
        let third = try coordinator.submitPanSou(share("MirrorCloudC"))
        let target = try #require(first.preselected)
        #expect(coordinator.outcome(for: first.id) == nil)
        #expect(coordinator.outcome(for: UUID()) == nil)
        let shown = [first.id, second.id]
        let completed = await coordinator.confirmBatch(target: target, rememberChoice: false, shown: shown)
        #expect(observed == [shown])
        #expect(coordinator.outcome(for: second.id) == completed)
        #expect(coordinator.outcome(for: third.id) == nil)
        coordinator.cancel()
        coordinator.lastOutcome = nil
        #expect(coordinator.outcome(for: first.id) == completed)
        #expect(coordinator.outcome(for: third.id) == nil)
        s.listing.set(Cloud.cloudFolder, [])
        _ = await watcher.pollCloud()
        s.listing.set(Cloud.cloudFolder, [Cloud.entry("NightGarden.mkv")])
        _ = await watcher.pollCloud()
        let candidate = try #require(watcher.cloudCandidates(for: first.id).first)
        #expect(watcher.cloudArrival(for: first.id) == nil)
        #expect(watcher.confirmCloudArrival(candidate.id, for: first.id))
        register(shown)
        #expect(watcher.cloudArrival(for: first.id) == candidate)
        #expect(!watcher.confirmCloudArrival(candidate.id, for: second.id))
        #expect(s.opened.requests.isEmpty)
    }

    @Test @MainActor func panSouOrMasterOptOutClearsConfirmedAndPendingAssociationsBetweenPolls() async throws {
        for master in [false, true] {
            let s = try Cloud.Setup(history: false); defer { s.remove() }
            enable(s.store)
            let watcher = s.watcher, confirmed = UUID(), pending = UUID()
            watcher.setCloudFolder(Cloud.cloudFolder)
            try #require(watcher.beginCloudWatch())
            s.listing.set(Cloud.cloudFolder, [])
            _ = await watcher.pollCloud()
            watcher.registerPanSouRequests([confirmed, pending])
            s.listing.set(Cloud.cloudFolder, [Cloud.entry("First.mkv"), Cloud.entry("Second.mkv")])
            _ = await watcher.pollCloud()
            let choice = try #require(watcher.cloudCandidates(for: confirmed).first)
            try #require(watcher.confirmCloudArrival(choice.id, for: confirmed))
            let other = try #require(watcher.cloudCandidates(for: pending).first)
            try #require(watcher.cloudArrival(for: confirmed) == choice)
            if master { s.store.value.vodEnabled = false }
            else { s.store.value.setVodOptIn(.panSou, to: false) }
            enable(s.store) // No read, poll or suspension between opt-out and opt-in.
            #expect(watcher.cloudArrival(for: confirmed) == nil)
            #expect(watcher.cloudCandidates(for: pending).isEmpty)
            #expect(!watcher.confirmCloudArrival(other.id, for: pending))
            #expect(watcher.isWatchingCloud && watcher.arrivals.count == 2)
        }
    }

    @Test @MainActor func panSouReRegistrationCannotClaimAnEarlierPollAfterOptOut() async throws {
        let s = try Cloud.Setup(history: false); defer { s.remove() }
        enable(s.store)
        let watcher = s.watcher, store = s.store, id = UUID()
        watcher.setCloudFolder(Cloud.cloudFolder)
        try #require(watcher.beginCloudWatch())
        s.listing.set(Cloud.cloudFolder, [])
        _ = await watcher.pollCloud()
        watcher.registerPanSouRequests([id])
        s.listing.duringListing = {
            store.value.setVodOptIn(.panSou, to: false)
            store.value.setVodOptIn(.panSou, to: true)
            watcher.registerPanSouRequests([id])
        }
        s.listing.set(Cloud.cloudFolder, [Cloud.entry("First.mkv")])
        _ = await watcher.pollCloud()
        s.listing.duringListing = nil
        #expect(watcher.cloudCandidates(for: id).isEmpty)
        s.listing.set(Cloud.cloudFolder, [Cloud.entry("First.mkv"), Cloud.entry("Second.mkv")])
        _ = await watcher.pollCloud()
        #expect(watcher.cloudCandidates(for: id).map(\.name) == ["Second.mkv"])
    }

    @Test @MainActor func noClientFailureAndUnrelatedSuccessStayBoundToTheirRequests() async throws {
        struct Refused: Error {}
        let f = try Fixture(); defer { f.remove() }
        enable(f.store)
        let c = f.coordinator
        c.didHandOffPanSou = { _ in Issue.record("Unconfirmed request reported as a success") }
        f.switches.helperInstalled = false
        let unavailable = try c.submitPanSou(share("GardenA"))
        c.dismissUnhandled()
        f.switches.helperInstalled = true
        f.system.failure = Refused()
        let failed = try c.submitPanSou(share("GardenB"))
        let target = try #require(failed.preselected)
        _ = await c.confirm(target: target, rememberChoice: false)
        f.system.failure = nil
        c.submit([f.magnet], origin: .external)
        let other = try #require(c.pending)
        let otherTarget = try #require(other.preselected)
        _ = await c.confirm(target: otherTarget, rememberChoice: false)
        guard case .noApplicationFound? = c.outcome(for: unavailable.id),
              case .failed? = c.outcome(for: failed.id),
              case .handedOff? = c.outcome(for: other.id)
        else { Issue.record("Outcomes were lost or crossed request IDs"); return }
        let disabled = try c.submitPanSou(share("GardenC"))
        f.store.value.setVodOptIn(.panSou, to: false)
        _ = await c.confirm(target: target, rememberChoice: false)
        #expect(c.outcome(for: disabled.id) == nil)
    }

    @Test @MainActor func oldReceiptsEvictEvenForASingleOversizeBatch() async throws {
        let f = try Fixture(); defer { f.remove() }
        enable(f.store)
        let c = f.coordinator
        let ids = try (0..<57).map { try c.submitPanSou(share("Garden\($0)")).id }
        let target = try #require(c.pending?.preselected)
        let result = await c.confirmBatch(target: target, rememberChoice: false, shown: ids)
        #expect(result != nil)
        for (i, id) in ids.enumerated() {
            #expect(c.outcome(for: id) == (i < 7 ? nil : result))
        }
    }

    private struct Auth {
        let vault = SubtitleAccountMemory()
        let credentials: TranslationCredentialStore
        let key = UUID().uuidString, bearer = UUID().uuidString, password = UUID().uuidString
        let session: URLSession
        init() throws {
            credentials = TranslationCredentialStore(service: "test.subtitle." + UUID().uuidString, backend: vault)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [HTTP.self]
            session = URLSession(configuration: config)
            try credentials.setToken(key, for: "app")
        }
        func client(slot: String? = "user", endpoint: URL? = nil) throws -> OpenSubtitlesRESTClient {
            var config = OpenSubtitlesRESTConfiguration(apiKeyAccount: "app", tokenAccount: slot, userAgent: "Fixture v1")
            if let endpoint { config.endpoint = endpoint }
            return try OpenSubtitlesRESTClient(configuration: config, credentials: credentials, session: session)
        }
        func finish() { session.invalidateAndCancel(); HTTP.respond = nil }
    }

    /// Hooks fire at exact credential boundaries; no timing assumptions or real vault.
    private final class InterleavedVault: TranslationCredentialStoring {
        let memory: TranslationCredentialStore
        var afterRead: (account: String, action: () async throws -> Void)?
        var onLocalRead: (() throws -> Void)?
        var onWrite: (() throws -> Void)?

        init(_ auth: Auth) { memory = auth.credentials }
        func token(for account: String) throws -> String? {
            try onLocalRead?()
            return try memory.token(for: account)
        }
        func tokenForRequest(_ account: String) async throws -> String? {
            let value = try memory.token(for: account)
            if let hook = afterRead, hook.account == account {
                afterRead = nil
                try await hook.action()
            }
            return value
        }
        func setToken(_ token: String?, for account: String) throws {
            try onWrite?()
            try memory.setToken(token, for: account)
        }
        func client(_ auth: Auth) throws -> OpenSubtitlesRESTClient {
            try OpenSubtitlesRESTClient(configuration: .init(apiKeyAccount: "app", tokenAccount: "user"),
                                        credentials: self, session: auth.session)
        }
    }

    private func sampleMedia() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("NightGarden-\(UUID()).mkv")
        try Data(repeating: 1, count: 150_000).write(to: file)
        return file
    }

    @Test func refreshedPreflightUsesNewKeyAndBearerWithoutReplayingDownload() async throws {
        let f = try Auth(); defer { f.finish() }
        let media = try sampleMedia(); defer { try? FileManager.default.removeItem(at: media) }
        let vault = InterleavedVault(f), key = UUID().uuidString
        let client = try vault.client(f)
        var paths: [String] = []
        HTTP.respond = { request in
            let path = try #require(request.url?.path)
            paths.append(path)
            if path == "/sample.srt" {
                #expect(request.value(forHTTPHeaderField: "Api-Key") == nil)
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                return (200, Data("sample".utf8))
            }
            let validKey = request.value(forHTTPHeaderField: "Api-Key") == key
            #expect(validKey)
            if path == "/api/v1/subtitles" { return (200, Data(#"{"data":[]}"#.utf8)) }
            let validBearer = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer
            #expect(validBearer)
            #expect(request.httpMethod == "POST")
            return (200, Data(#"{"link":"https://dl.opensubtitles.com/sample.srt"}"#.utf8))
        }
        vault.afterRead = ("app", { try client.saveAPIKey(key) })
        _ = try await client.search(mediaURL: media)
        try client.saveLoginToken("stale\ninvalid")
        vault.afterRead = ("user", { try client.saveLoginToken(f.bearer) })
        let hit = OnlineSubtitleHit(id: "1", language: "en", fileName: "f.srt", release: "f",
                                    rating: 0, downloads: 0, format: "srt", downloadID: "1")
        let data = try await client.download(hit)
        #expect(data == Data("sample".utf8))
        #expect(paths == ["/api/v1/subtitles", "/api/v1/download", "/sample.srt"])
    }

    @Test func searchRechecksLoginRouteAndLogoutBeforeSending() async throws {
        let f = try Auth(); defer { f.finish() }
        let media = try sampleMedia(); defer { try? FileManager.default.removeItem(at: media) }
        let vault = InterleavedVault(f)
        let client = try vault.client(f)
        var paths: [String] = []
        HTTP.respond = { request in
            let url = try #require(request.url)
            paths.append(url.path)
            if url.path == "/api/v1/login" {
                return (200, Data(#"{"token":"\#(f.bearer)","base_url":"vip-api.opensubtitles.com"}"#.utf8))
            }
            let active = paths.count < 4
            let correct = request.value(forHTTPHeaderField: "Authorization") == (active ? "Bearer " + f.bearer : nil)
            #expect(correct)
            #expect(url.host == (active ? "vip-api.opensubtitles.com" : "api.opensubtitles.com"))
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        vault.afterRead = ("user", { _ = try await client.login(username: "fixture", password: f.password) })
        _ = try await client.search(mediaURL: media)
        vault.afterRead = ("user", { try await client.logout() })
        _ = try await client.search(mediaURL: media)
        #expect(paths == ["/api/v1/login", "/api/v1/subtitles", "/api/v1/logout", "/api/v1/subtitles"])
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func preflightDistinguishesRealCancellationFromCredentialErrors() async throws {
        let f = try Auth(); defer { f.finish() }
        let media = try sampleMedia(); defer { try? FileManager.default.removeItem(at: media) }
        let vault = InterleavedVault(f)
        let client = try vault.client(f)
        HTTP.respond = { _ in Issue.record("Cancelled search sent a request"); throw URLError(.badURL) }
        vault.afterRead = ("app", { throw CancellationError() })
        await #expect(throws: REST.credentialUnavailable) { try await client.search(mediaURL: media) }
        vault.afterRead = ("app", {
            try client.saveLoginToken(f.bearer)
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let search = Task { try await client.search(mediaURL: media) }
        await #expect(throws: CancellationError.self) { _ = try await search.value }
    }

    @Test func supersededLoginRevokesOnlyTheUnadoptedTokenWithItsIssuingKey() async throws {
        for adopted in [false, true] {
            let f = try Auth(); defer { f.finish() }
            let client = try f.client(), editor = try f.client()
            let newKey = UUID().uuidString, winner = adopted ? f.bearer : UUID().uuidString
            var methods: [String] = []
            HTTP.respond = { request in
                methods.append(request.httpMethod ?? "")
                if request.httpMethod == "POST" {
                    try editor.saveAPIKey(newKey)
                    try editor.saveLoginToken(winner)
                    return (200, Data(#"{"token":"\#(f.bearer)","base_url":"vip-api.opensubtitles.com"}"#.utf8))
                }
                #expect(request.url?.absoluteString == "https://vip-api.opensubtitles.com/api/v1/logout")
                let valid = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer &&
                    request.value(forHTTPHeaderField: "Api-Key") == f.key
                #expect(valid)
                #expect(try HTTP.payload(request).isEmpty)
                return (429, Data())
            }
            await #expect(throws: CancellationError.self) { try await client.login(username: "fixture", password: f.password) }
            #expect(methods == (adopted ? ["POST"] : ["POST", "DELETE"]))
            #expect(f.vault.matches(["app": newKey, "user": winner]))
        }
    }

    @Test func cancelledAfterPostStillRevokesAnUnpublishedLogin() async throws {
        let f = try Auth(); defer { f.finish() }
        let vault = InterleavedVault(f)
        let client = try vault.client(f)
        var methods: [String] = []
        HTTP.respond = { request in
            methods.append(request.httpMethod ?? "")
            if request.httpMethod == "POST" { return (200, Data(#"{"token":"\#(f.bearer)"}"#.utf8)) }
            #expect(request.url?.absoluteString == "https://api.opensubtitles.com/api/v1/logout")
            let valid = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer
            #expect(valid)
            return (200, Data())
        }
        let start = AsyncStream<Void>.makeStream()
        let login = Task {
            for await _ in start.stream { break }
            return try await client.login(username: "fixture", password: f.password)
        }
        vault.onWrite = { login.cancel(); throw REST.credentialUnavailable }
        defer { vault.onWrite = nil }
        start.continuation.yield(())
        start.continuation.finish()
        await #expect(throws: CancellationError.self) { _ = try await login.value }
        #expect(methods == ["POST", "DELETE"])
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func blockedLogoutVaultReadDoesNotBlockSignedOutSearch() async throws {
        let f = try Auth(); defer { f.finish() }
        let media = try sampleMedia(); defer { try? FileManager.default.removeItem(at: media) }
        let vault = InterleavedVault(f)
        let client = try vault.client(f)
        try client.saveLoginToken(f.bearer)
        let reading = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        var methods: [String] = []
        vault.onLocalRead = {
            reading.continuation.yield(())
            reading.continuation.finish()
            if release.wait(timeout: .now() + 5) != .success { Issue.record("The slot lock blocked search") }
        }
        HTTP.respond = { request in
            methods.append(request.httpMethod ?? "")
            if request.httpMethod == "GET" { #expect(request.value(forHTTPHeaderField: "Authorization") == nil) }
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        let logout = Task { try await client.logout() }
        for await _ in reading.stream { break }
        do {
            defer { release.signal() }
            _ = try await client.search(mediaURL: media)
        }
        try await logout.value
        #expect(methods == ["GET", "DELETE"])
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func loginStoresOnlyBearerAndLogoutUsesTheTrustedHostAcrossClients() async throws {
        let f = try Auth(); defer { f.finish() }
        let c = try f.client()
        try c.saveLoginToken(UUID().uuidString)
        var paths: [String] = []
        let password = "  \(f.password)\"\\  "
        HTTP.respond = { req in
            let url = try #require(req.url)
            paths.append(url.path)
            let validKey = req.value(forHTTPHeaderField: "Api-Key") == f.key
            #expect(validKey)
            #expect(req.value(forHTTPHeaderField: "User-Agent") == "Fixture v1")
            #expect(req.value(forHTTPHeaderField: "Cookie") == nil)
            if url.path == "/api/v1/login" {
                #expect(url.host == "api.opensubtitles.com")
                #expect(url.query == nil)
                #expect(req.httpMethod == "POST")
                #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
                let body = try JSONDecoder().decode([String: String].self, from: HTTP.payload(req))
                let valid = body == ["username": "fixture", "password": password]
                #expect(valid)
                return (200, Data(#"{"token":"\#(f.bearer)","base_url":"vip-api.opensubtitles.com","status":200}"#.utf8))
            }
            #expect(url.host == "vip-api.opensubtitles.com")
            let valid = req.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer
            #expect(valid)
            if url.path == "/api/v1/subtitles" { return (200, Data(#"{"data":[]}"#.utf8)) }
            #expect(req.httpMethod == "DELETE")
            #expect(try HTTP.payload(req).isEmpty)
            #expect(f.vault.matches(["app": f.key]))
            return (200, Data("{}".utf8))
        }
        let token = try await c.login(username: "fixture", password: password)
        #expect(f.vault.matches(["app": f.key, "user": f.bearer]))
        var printed = ""
        dump(token, to: &printed)
        let hidden = !("\(token) \(String(reflecting: token)) " + printed).contains(f.bearer)
        #expect(hidden)
        #expect(Mirror(reflecting: token).children.isEmpty)
        let media = FileManager.default.temporaryDirectory.appendingPathComponent("NightGarden-\(UUID()).mkv")
        try Data(repeating: 1, count: 150_000).write(to: media)
        defer { try? FileManager.default.removeItem(at: media) }
        let other = try f.client()
        _ = try await other.search(mediaURL: media)
        try await other.logout()
        try await c.logout()
        #expect(f.vault.matches(["app": f.key]))
        #expect(paths == ["/api/v1/login", "/api/v1/subtitles", "/api/v1/logout"])
    }

    @Test func failuresAreTypedRedactedAndDoNotReplaceThePreviousLogin() async throws {
        let f = try Auth(); defer { f.finish() }
        let c = try f.client()
        try c.saveLoginToken(f.bearer)
        let cases: [(Int, REST)] = [(401, .invalidCredentials), (403, .unauthorized), (406, .rateLimited),
                                    (429, .rateLimited), (500, .http(500)), (307, .invalidResponse), (0, .network)]
        var count = 0
        for (status, expected) in cases {
            HTTP.respond = { _ in
                count += 1
                if status == 0 {
                    throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: f.password])
                }
                return (status, Data((f.bearer + f.password + f.key).utf8))
            }
            do {
                try await c.login(username: "fixture", password: f.password)
                Issue.record("Unexpected successful login")
            } catch let failure as REST {
                #expect(failure == expected)
                let diagnostic = failure.localizedDescription + String(reflecting: failure)
                let hidden = [f.password, f.bearer, f.key].allSatisfy { !diagnostic.contains($0) }
                #expect(hidden)
            }
        }
        #expect(count == cases.count)
        #expect(f.vault.matches(["app": f.key, "user": f.bearer]))
    }

    @Test func malformedBearerEchoUnsafeHostAndOversizedSuccessNeverPersist() async throws {
        let f = try Auth(); defer { f.finish() }
        let c = try f.client()
        for body in [
            "{}", #"{"token":""}"#, #"{"token":"prefix\r\nsuffix"}"#, #"{"token":"has space"}"#,
            #"{"token":"\#(f.password)"}"#, #"{"token":"\#(f.key)"}"#,
            #"{"token":"sample","base_url":"vip-api.opensubtitles.com.example.invalid"}"#,
            #"{"token":"sample","base_url":"https://api.opensubtitles.com"}"#,
            #"{"token":"sample","status":401}"#, #"{"token":"\#(String(repeating: "a", count: 8193))"}"#
        ] {
            HTTP.respond = { _ in (200, Data(body.utf8)) }
            await #expect(throws: REST.invalidResponse) { try await c.login(username: "fixture", password: f.password) }
        }
        HTTP.respond = { _ in (200, Data(repeating: 65, count: 65_537)) }
        await #expect(throws: REST.tooLarge) { try await c.login(username: "fixture", password: f.password) }
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func invalidInputUnsafeOriginAndDisabledOrAliasedSlotNeverUseNetwork() async throws {
        let f = try Auth(); defer { f.finish() }
        HTTP.respond = { _ in Issue.record("Unexpected network call"); throw URLError(.badURL) }
        let c = try f.client()
        for (name, password) in [("", "x"), (" \t", "x"), ("name\n", "x"), ("name", ""),
                                 (String(repeating: "x", count: 257), "x"), ("name", String(repeating: "x", count: 4097))] {
            await #expect(throws: REST.invalidCredentials) { try await c.login(username: name, password: password) }
        }
        for url in ["https://elsewhere.invalid/api/v1", "https://api.opensubtitles.com:444/api/v1",
                    "https://api.opensubtitles.com/elsewhere"] {
            let other = try f.client(endpoint: URL(string: url))
            await #expect(throws: REST.invalidResponse) { try await other.login(username: "fixture", password: f.password) }
        }
        for slot: String? in [nil, "", "app"] {
            let other = try f.client(slot: slot)
            await #expect(throws: REST.unauthorized) { try await other.login(username: "fixture", password: f.password) }
            await #expect(throws: REST.unauthorized) { try await other.logout() }
        }
        #expect(f.vault.matches(["app": f.key]))
        try c.saveAPIKey(nil)
        await #expect(throws: REST.missingAPIKey) { try await c.login(username: "fixture", password: f.password) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await c.login(username: "fixture", password: f.password)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
    }

    @Test func failedStoreAndSupersededLoginCannotPublishANewToken() async throws {
        let f = try Auth(); defer { f.finish() }
        let c = try f.client(), editor = try f.client()
        HTTP.respond = { _ in (200, Data(#"{"token":"issued"}"#.utf8)) }
        f.vault.denyWrite.withLock { $0 = true }
        await #expect(throws: REST.credentialUnavailable) { try await c.login(username: "fixture", password: f.password) }
        #expect(f.vault.matches(["app": f.key]))
        f.vault.denyWrite.withLock { $0 = false }
        HTTP.respond = { _ in
            try editor.saveLoginToken(f.bearer)
            return (200, Data(#"{"token":"late"}"#.utf8))
        }
        await #expect(throws: CancellationError.self) { try await c.login(username: "fixture", password: f.password) }
        #expect(f.vault.matches(["app": f.key, "user": f.bearer]))
    }

    @Test func cancelledAfterLocalDeleteStillRevokesAtTheTrustedHost() async throws {
        let f = try Auth(); defer { f.finish() }
        let vault = InterleavedVault(f)
        let client = try vault.client(f)
        var methods: [String] = []
        HTTP.respond = { request in
            methods.append(request.httpMethod ?? "")
            if request.httpMethod == "POST" {
                return (200, Data(#"{"token":"\#(f.bearer)","base_url":"vip-api.opensubtitles.com"}"#.utf8))
            }
            #expect(request.url?.absoluteString == "https://vip-api.opensubtitles.com/api/v1/logout")
            let valid = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer &&
                request.value(forHTTPHeaderField: "Api-Key") == f.key
            #expect(valid)
            #expect((try? HTTP.payload(request).isEmpty) == true)
            return (200, Data())
        }
        try await client.login(username: "fixture", password: f.password)
        let start = AsyncStream<Void>.makeStream()
        let logout = Task {
            for await _ in start.stream { break }
            try await client.logout()
        }
        // API-key lookup for DELETE follows the actual vault removal. Cancel
        // the original logout at this boundary, before the HTTP preflight.
        vault.afterRead = ("app", {
            #expect(f.vault.matches(["app": f.key]))
            logout.cancel()
        })
        defer { vault.afterRead = nil }
        start.continuation.yield(())
        start.continuation.finish()
        try await logout.value
        #expect(logout.isCancelled)
        #expect(methods == ["POST", "DELETE"])
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func unreadableAdoptionNeverRevokesAPossiblyReissuedBearer() async throws {
        for invalidRoute in [false, true] {
            let f = try Auth(); defer { f.finish() }
            let vault = InterleavedVault(f)
            let client = try vault.client(f)
            try client.saveLoginToken(f.bearer)
            var reads = 0
            vault.onLocalRead = {
                reads += 1
                throw REST.credentialUnavailable
            }
            f.vault.denyWrite.withLock { $0 = true }
            var methods: [String] = []
            HTTP.respond = { request in
                methods.append(request.httpMethod ?? "")
                let host = invalidRoute ? "elsewhere.invalid" : "api.opensubtitles.com"
                return (200, Data(#"{"token":"\#(f.bearer)","base_url":"\#(host)"}"#.utf8))
            }
            let expected: REST = invalidRoute ? .invalidResponse : .credentialUnavailable
            await #expect(throws: expected) { try await client.login(username: "fixture", password: f.password) }
            #expect(reads == 1)
            #expect(methods == ["POST"])
            #expect(f.vault.matches(["app": f.key, "user": f.bearer]))
        }
    }

    @Test func logoutRevokesHeldBearerEvenWhenLocalDeleteFails() async throws {
        for status in [200, 429] {
            let f = try Auth(); defer { f.finish() }
            let client = try f.client()
            var methods: [String] = []
            HTTP.respond = { request in
                methods.append(request.httpMethod ?? "")
                if request.httpMethod == "POST" {
                    return (200, Data(#"{"token":"\#(f.bearer)","base_url":"vip-api.opensubtitles.com"}"#.utf8))
                }
                if request.httpMethod == "GET" {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                    return (200, Data(#"{"data":[]}"#.utf8))
                }
                #expect(request.url?.absoluteString == "https://vip-api.opensubtitles.com/api/v1/logout")
                let valid = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer &&
                    request.value(forHTTPHeaderField: "Api-Key") == f.key
                #expect(valid)
                #expect((try? HTTP.payload(request).isEmpty) == true)
                return (status, Data())
            }
            try await client.login(username: "fixture", password: f.password)
            f.vault.denyWrite.withLock { $0 = true }
            await #expect(throws: REST.credentialUnavailable) { try await client.logout() }
            #expect(f.vault.matches(["app": f.key, "user": f.bearer]))
            let media = try sampleMedia(); defer { try? FileManager.default.removeItem(at: media) }
            _ = try await client.search(mediaURL: media)
            #expect(methods == ["POST", "DELETE", "GET"])
        }
    }

    @Test func logoutStillClearsUnreadableSlotWithoutInventingABearer() async throws {
        let f = try Auth(); defer { f.finish() }
        let vault = InterleavedVault(f)
        let client = try vault.client(f)
        try client.saveLoginToken(f.bearer)
        vault.onLocalRead = { throw REST.credentialUnavailable }
        HTTP.respond = { _ in Issue.record("No bearer was available"); throw URLError(.badURL) }
        await #expect(throws: REST.credentialUnavailable) { try await client.logout() }
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func invalidLoginRouteRevokesOnlyUnusedBearerAtIssuingOrigin() async throws {
        for adopted in [false, true] {
            let f = try Auth(); defer { f.finish() }
            let client = try f.client(endpoint: URL(string: "https://vip-api.opensubtitles.com/api/v1"))
            let existing = adopted ? f.bearer : UUID().uuidString
            try client.saveLoginToken(existing)
            var methods: [String] = []
            HTTP.respond = { request in
                methods.append(request.httpMethod ?? "")
                if request.httpMethod == "POST" {
                    #expect(request.url?.absoluteString == "https://vip-api.opensubtitles.com/api/v1/login")
                    return (200, Data(#"{"token":"\#(f.bearer)","base_url":"api.opensubtitles.com.example.invalid"}"#.utf8))
                }
                #expect(request.url?.absoluteString == "https://vip-api.opensubtitles.com/api/v1/logout")
                let valid = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer &&
                    request.value(forHTTPHeaderField: "Api-Key") == f.key
                #expect(valid)
                #expect((try? HTTP.payload(request).isEmpty) == true)
                return (429, Data())
            }
            await #expect(throws: REST.invalidResponse) { try await client.login(username: "fixture", password: f.password) }
            #expect(methods == (adopted ? ["POST"] : ["POST", "DELETE"]))
            #expect(f.vault.matches(["app": f.key, "user": existing]))
        }
    }

    @Test func invalidRouteCannotPromoteAnEchoOrMalformedTokenToBearer() async throws {
        let f = try Auth(); defer { f.finish() }
        let client = try f.client()
        for token in [f.password, f.key, "has space"] {
            HTTP.respond = { request in
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                return (200, Data(#"{"token":"\#(token)","base_url":"elsewhere.invalid"}"#.utf8))
            }
            await #expect(throws: REST.invalidResponse) { try await client.login(username: "fixture", password: f.password) }
        }
        #expect(f.vault.matches(["app": f.key]))
    }

    @Test func failedRevocationDoesNotRestoreOrEraseAnotherSession() async throws {
        let f = try Auth(); defer { f.finish() }
        let c = try f.client(), editor = try f.client()
        try c.saveLoginToken(f.bearer)
        HTTP.respond = { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: REST.network) { try await c.logout() }
        #expect(f.vault.matches(["app": f.key]))
        try c.saveLoginToken(f.bearer)
        let other = UUID().uuidString
        HTTP.respond = { _ in
            try editor.saveLoginToken(other)
            return (429, Data())
        }
        await #expect(throws: REST.rateLimited) { try await c.logout() }
        #expect(f.vault.matches(["app": f.key, "user": other]))
    }

    @Test func discardUnpublishedRevokesOnceForEmptySlotAndDifferentTokenAtTrustedHost() async throws {
        let different = UUID().uuidString
        let cases: [(existing: String?, invalidRoute: Bool)] = [
            (nil, false),
            (nil, true),
            (different, false),
            (different, true)
        ]
        for (existing, invalidRoute) in cases {
            let f = try Auth(); defer { f.finish() }
            let endpoint = invalidRoute ? URL(string: "https://vip-api.opensubtitles.com/api/v1") : nil
            let client = try f.client(endpoint: endpoint)
            if let existing { try client.saveLoginToken(existing) }
            if !invalidRoute { f.vault.denyWrite.withLock { $0 = true } }
            var methods: [String] = []
            HTTP.respond = { request in
                methods.append(request.httpMethod ?? "")
                if request.httpMethod == "POST" {
                    let host = invalidRoute ? "elsewhere.invalid" : "vip-api.opensubtitles.com"
                    return (200, Data(#"{"token":"\#(f.bearer)","base_url":"\#(host)"}"#.utf8))
                }
                #expect(request.url?.absoluteString == "https://vip-api.opensubtitles.com/api/v1/logout")
                let valid = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + f.bearer &&
                    request.value(forHTTPHeaderField: "Api-Key") == f.key
                #expect(valid)
                #expect((try? HTTP.payload(request).isEmpty) == true)
                return (200, Data())
            }
            let expectedError: REST = invalidRoute ? .invalidResponse : .credentialUnavailable
            await #expect(throws: expectedError) { try await client.login(username: "fixture", password: f.password) }
            #expect(methods == ["POST", "DELETE"])
            if let existing {
                #expect(f.vault.matches(["app": f.key, "user": existing]))
            } else {
                #expect(f.vault.matches(["app": f.key]))
            }
        }
    }
}
