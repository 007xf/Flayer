import Foundation
import Testing
@testable import Flayer

@Suite("Cloud token actor", .serialized)
struct CloudTokenManagerTests {
    static func answer(access: String = "access-new", refresh: String? = nil, expiresIn: Int = 3920) -> String {
        let refreshPart = refresh.map { #","refresh_token":"\#($0)""# } ?? ""
        return #"{"token_type":"Bearer","access_token":"\#(access)","expires_in":\#(expiresIn)\#(refreshPart)}"#
    }

    struct Fixture {
        let credentials = InMemoryCloudCredentials()
        let clock = CloudTestClock()
        let key = CloudRandom.accountKey()
        var vault: CloudTokenVault { CloudTokenVault(store: credentials) }

        func manager(server: CloudStubServer, secret: String? = nil, service: CloudService = .oneDrive,
                     onNeedsSignIn: (@Sendable () -> Void)? = nil) -> CloudTokenManager {
            let endpoint = CloudTokenEndpoint(service: service, url: URL(string: server.address + "/token")!, clientID: "stub-client",
                                              clientSecret: secret, clock: clock.clock)
            return CloudTokenManager(service: service, accountKey: key, vault: vault, endpoint: endpoint, clock: clock.clock,
                                     onNeedsSignIn: onNeedsSignIn)
        }

        func store(access: String? = "access-old", expiresIn: TimeInterval = 3600, refresh: String = "refresh-old",
                   service: CloudService = .oneDrive) throws {
            let record = CloudTokenRecord(refreshToken: refresh, accessToken: access, accessTokenExpiry: clock.now.addingTimeInterval(expiresIn),
                                          accountID: "stub-account-id", displayName: "Stub Person")
            try vault.save(record, service: service, accountKey: key)
        }

        func record(service: CloudService = .oneDrive) throws -> CloudTokenRecord {
            try #require(try vault.load(service: service, accountKey: key))
        }
    }

    @Test func aTokenWellBeforeExpiryNeedsNoRequest() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.answer()) }; defer { server.stop() }
        let fixture = Fixture(); try fixture.store()
        let manager = fixture.manager(server: server)
        #expect(try await manager.accessToken() == "access-old")
        #expect(server.requests.isEmpty)
    }

    @Test func aTokenCloseToExpiryIsRefreshedFirstAndExpiresInComesFromTheAnswer() async throws {
        let server = try await CloudStubServer.start { _, count in .json(Self.answer(access: "access-\(count)", expiresIn: count == 1 ? 3920 : 1800)) }
        defer { server.stop() }
        let fixture = Fixture(); try fixture.store(expiresIn: 60)
        let manager = fixture.manager(server: server)
        #expect(try await manager.accessToken() == "access-1")
        let first = try fixture.record()
        #expect(first.accessTokenExpiry == fixture.clock.now.addingTimeInterval(3920), "Not 3600: the answer decides")
        #expect(first.accessToken == "access-1" && first.refreshToken == "refresh-old", "No rotation: the old refresh token stays")
        let request = try #require(server.requests.first)
        #expect(request.form["grant_type"] == "refresh_token" && request.form["refresh_token"] == "refresh-old" && request.form["client_id"] == "stub-client")
        // Still valid shortly before the leeway: no second request.
        fixture.clock.advance(3920 - 121)
        #expect(try await manager.accessToken() == "access-1")
        #expect(server.requests.count == 1)
        // Inside the leeway: refreshed again, with the new lifetime.
        fixture.clock.advance(2)
        #expect(try await manager.accessToken() == "access-2")
        #expect(try fixture.record().accessTokenExpiry == fixture.clock.now.addingTimeInterval(1800))
    }

    @Test func tenConcurrentCallersCauseOneRefreshRequest() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.answer(access: "access-shared"), delay: 0.4) }; defer { server.stop() }
        let fixture = Fixture(); try fixture.store(expiresIn: 10)
        let manager = fixture.manager(server: server)
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<10 { group.addTask { try await manager.accessToken() } }
            var all: [String] = []
            for try await token in group { all.append(token) }
            return all
        }
        #expect(tokens.count == 10 && Set(tokens) == ["access-shared"])
        #expect(server.requests.count == 1)
    }

    @Test func aRotatedRefreshTokenIsStoredBeforeTheNewAccessTokenIsUsed() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.answer(access: "access-rot", refresh: "refresh-rotated")) }
        defer { server.stop() }
        let fixture = Fixture(); try fixture.store(expiresIn: 10)
        let manager = fixture.manager(server: server)
        #expect(try await manager.accessToken() == "access-rot")
        #expect(try fixture.record().refreshToken == "refresh-rotated")

        // A Keychain that refuses the write: the new access token is not handed out.
        let second = Fixture(); try second.store(expiresIn: 10)
        let failing = second.manager(server: server)
        second.credentials.failWrites = true
        await #expect(throws: CloudError(.keychain, service: .oneDrive)) { _ = try await failing.accessToken() }
        second.credentials.failWrites = false
        #expect(try second.record().refreshToken == "refresh-old")
    }

    @Test func invalidGrantMarksTheAccountAndStopsAllRequests() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(#"{"error":"invalid_grant","error_description":"gone"}"#, status: 400) }
        defer { server.stop() }
        let marks = CloudLockedBox(0)
        let fixture = Fixture(); try fixture.store(expiresIn: 10)
        let manager = fixture.manager(server: server, onNeedsSignIn: { marks.set(marks.get() + 1) })
        #expect(await !manager.needsSignIn)
        await #expect(throws: CloudError(.needsSignIn, status: 400, service: .oneDrive)) { _ = try await manager.accessToken() }
        #expect(await manager.needsSignIn)
        #expect(marks.get() == 1)
        let stored = try fixture.record()
        #expect(stored.needsSignIn && stored.accessToken == nil, "The mark survives a restart and the dead access token is dropped")
        #expect(manager.recordedNeedsSignIn && manager.latestAccessToken == nil)
        await #expect(throws: CloudError(.needsSignIn, service: .oneDrive)) { _ = try await manager.accessToken() }
        await #expect(throws: CloudError(.needsSignIn, service: .oneDrive)) { _ = try await manager.accessToken(replacing: "x") }
        #expect(server.requests.count == 1, "No further request after the mark")

        // A new manager over the same item (a restart) knows too.
        let restarted = fixture.manager(server: server)
        await #expect(throws: CloudError(.needsSignIn, service: .oneDrive)) { _ = try await restarted.accessToken() }
        #expect(server.requests.count == 1)

        // A new sign-in clears the mark and keeps the account's identity.
        let grant = CloudTokenGrant(accessToken: "access-new-signin", refreshToken: "refresh-new-signin",
                                    expiresAt: fixture.clock.now.addingTimeInterval(3000), scope: nil)
        try await manager.adopt(grant)
        #expect(await !manager.needsSignIn)
        #expect(!manager.recordedNeedsSignIn && manager.latestAccessToken == grant.accessToken)
        #expect(try await manager.accessToken() == "access-new-signin")
        let adopted = try fixture.record()
        #expect(!adopted.needsSignIn && adopted.refreshToken == "refresh-new-signin" && adopted.displayName == "Stub Person")
    }

    @Test func otherTokenEndpointErrorsDoNotMarkTheAccount() async throws {
        let server = try await CloudStubServer.start { _, count in count == 1 ? .status(503) : .json(Self.answer()) }; defer { server.stop() }
        let fixture = Fixture(); try fixture.store(expiresIn: 10)
        let manager = fixture.manager(server: server)
        await #expect(throws: CloudError(.server, status: 503, service: .oneDrive)) { _ = try await manager.accessToken() }
        #expect(await !manager.needsSignIn)
        #expect(try await manager.accessToken() == "access-new")
    }

    @Test func aRejectedTokenIsReplacedOnlyOnce() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.answer(access: "access-fresh")) }; defer { server.stop() }
        let fixture = Fixture(); try fixture.store()
        let manager = fixture.manager(server: server)
        #expect(try await manager.accessToken(replacing: "access-old") == "access-fresh")
        #expect(try await manager.accessToken(replacing: "access-old") == "access-fresh", "Another caller already replaced it")
        #expect(server.requests.count == 1)
    }

    @Test func theSecretIsSentForGoogleWhenConfiguredAndOmittedOtherwise() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.answer()) }; defer { server.stop() }
        let withSecret = Fixture(); try withSecret.store(expiresIn: 5, service: .googleDrive)
        _ = try await withSecret.manager(server: server, secret: "stub-secret", service: .googleDrive).accessToken()
        let without = Fixture(); try without.store(expiresIn: 5, service: .googleDrive)
        _ = try await without.manager(server: server, secret: nil, service: .googleDrive).accessToken()
        let microsoft = Fixture(); try microsoft.store(expiresIn: 5, service: .oneDrive)
        _ = try await microsoft.manager(server: server, secret: "stub-secret", service: .oneDrive).accessToken()
        #expect(server.requests[0].form["client_secret"] == "stub-secret")
        #expect(server.requests[1].form["client_secret"] == nil)
        #expect(server.requests[2].form["client_secret"] == nil)
    }

    @Test func theKeychainItemHasTheDocumentedNameAndRemovalDeletesIt() async throws {
        let server = try await CloudStubServer.start { _, _ in .json(Self.answer()) }; defer { server.stop() }
        let fixture = Fixture(); try fixture.store(service: .googleDrive)
        #expect(CloudTokenVault.keychainService == "org.flayer.cloud")
        #expect(Array(fixture.credentials.items.keys) == ["gdrive/" + fixture.key])
        let manager = fixture.manager(server: server, service: .googleDrive)
        #expect(try await manager.identity().displayName == "Stub Person")
        try await manager.updateIdentity(accountID: "other-id", displayName: nil)
        #expect(try fixture.record(service: .googleDrive).accountID == "other-id")
        fixture.credentials.failWrites = true
        await #expect(throws: CloudError(.keychain, service: .googleDrive)) { try await manager.remove() }
        #expect(try await manager.accessToken() == "access-old")
        #expect(!fixture.credentials.items.isEmpty)
        fixture.credentials.failWrites = false
        try await manager.remove()
        #expect(fixture.credentials.items.isEmpty)
        #expect(manager.recordedNeedsSignIn && manager.latestAccessToken == nil)
        await #expect(throws: CloudError(.needsSignIn, service: .googleDrive)) { _ = try await manager.accessToken() }
    }

    @Test func aPickerGrantWithoutRotationRetainsOnlyAMatchingAccountsRefreshToken() async throws {
        let server = try await CloudStubServer.start { _, _ in .status(500) }
        defer { server.stop() }
        let fixture = Fixture()
        try fixture.store(service: .googleDrive)
        let manager = fixture.manager(server: server, service: .googleDrive)
        let pickerGrant = CloudTokenGrant(accessToken: "stub-picker", refreshToken: nil,
                                          expiresAt: fixture.clock.now.addingTimeInterval(1800), scope: nil)
        await #expect(throws: CloudError(.invalidResponse, service: .googleDrive)) {
            try await manager.adopt(pickerGrant, accountID: "different-id", allowExistingRefreshToken: true)
        }
        #expect(try fixture.record(service: .googleDrive).accessToken == "access-old")
        try await manager.adopt(pickerGrant, accountID: "stub-account-id", allowExistingRefreshToken: true)
        #expect(try await manager.accessToken() == "stub-picker")
        #expect(try fixture.record(service: .googleDrive).refreshToken == "refresh-old")
    }

    @Test func aNewSignInWinsAgainstAnInFlightRefresh() async throws {
        let received = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { received.continuation.finish(); release.continuation.finish() }
        let server = try await CloudStubServer.start { _, _ in
            var reply = CloudStubServer.Reply.json(#"{"error":"invalid_grant"}"#, status: 400)
            reply.beforeSend = {
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            received.continuation.yield(())
            return reply
        }
        defer { server.stop() }
        let fixture = Fixture()
        try fixture.store(expiresIn: 5)
        let manager = fixture.manager(server: server)
        let refreshing = Task {
            defer { received.continuation.finish() }
            return try await manager.accessToken()
        }
        var requests = received.stream.makeAsyncIterator()
        #expect(await requests.next() != nil)
        let grant = CloudTokenGrant(accessToken: "stub-replacement", refreshToken: "stub-rotation",
                                    expiresAt: fixture.clock.now.addingTimeInterval(1800), scope: nil)
        try await manager.adopt(grant)
        release.continuation.finish()
        #expect(try await refreshing.value == grant.accessToken)
        #expect(try fixture.record().refreshToken == grant.refreshToken)
        #expect(!manager.recordedNeedsSignIn)
    }

    @Test func recordsAndGrantsNeverPrintTheirSecrets() throws {
        let record = CloudTokenRecord(refreshToken: "refresh-secret-value", accessToken: "access-secret-value", accessTokenExpiry: Date())
        let text = "\(record) \(String(reflecting: record)) \(String(describing: Mirror(reflecting: record).children.count))"
        #expect(!text.contains("secret-value"))
        let grant = CloudTokenGrant(accessToken: "access-secret-value", refreshToken: "r", expiresAt: Date(), scope: nil)
        #expect(!"\(grant)\(String(reflecting: grant))".contains("secret-value"))
        // An old or damaged item reads as missing, not as a crash.
        let credentials = InMemoryCloudCredentials()
        try credentials.setToken("not json", for: "onedrive/abc")
        #expect(try CloudTokenVault(store: credentials).load(service: .oneDrive, accountKey: "abc") == nil)
    }
}
