import Foundation
import Testing
@testable import Flayer

@Suite("Cloud HTTP client", .serialized)
struct CloudHTTPClientTests {
    struct Setup {
        let api: CloudStubServer
        let tokens: CloudStubServer
        let clock = CloudTestClock()
        let credentials = InMemoryCloudCredentials()
        let manager: CloudTokenManager
        let client: CloudHTTPClient

        init(service: CloudService = .oneDrive, api handler: @escaping CloudStubServer.Handler) async throws {
            api = try await CloudStubServer.start(handler)
            tokens = try await CloudStubServer.start { _, count in
                .json(#"{"access_token":"access-B\#(count)","expires_in":3920,"refresh_token":"refresh-B\#(count)"}"#)
            }
            let key = CloudRandom.accountKey()
            let vault = CloudTokenVault(store: credentials)
            try vault.save(CloudTokenRecord(refreshToken: "refresh-A", accessToken: "access-A", accessTokenExpiry: clock.now.addingTimeInterval(3600)),
                           service: service, accountKey: key)
            let endpoint = CloudTokenEndpoint(service: service, url: URL(string: tokens.address + "/token")!, clientID: "stub-client",
                                              clientSecret: nil, clock: clock.clock)
            manager = CloudTokenManager(service: service, accountKey: key, vault: vault, endpoint: endpoint, clock: clock.clock)
            client = CloudHTTPClient(service: service, tokens: manager, clock: clock.clock, timeout: 10)
        }

        func stop() { api.stop(); tokens.stop() }
        func url(_ path: String) -> URL { URL(string: api.address + path)! }
    }

    @Test func theBearerTokenIsAdded() async throws {
        let setup = try await Setup { _, _ in .json(#"{"ok":true}"#) }; defer { setup.stop() }
        let response = try await setup.client.send(CloudRequest(url: setup.url("/items?x=1"), headers: ["Range": "bytes=0-0"]))
        #expect(response.status == 200 && response.headers["content-type"] == "application/json")
        let request = try #require(setup.api.requests.first)
        #expect(request.headers["authorization"] == "Bearer access-A" && request.headers["range"] == "bytes=0-0")
        #expect(request.headers["cookie"] == nil)
        struct Answer: Decodable { let ok: Bool }
        #expect(try await setup.client.json(Answer.self, CloudRequest(url: setup.url("/again"))).ok)
    }

    @Test func aRequestWithoutAuthorizationSendsNoToken() async throws {
        let setup = try await Setup { _, _ in .status(200) }; defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/download"), headers: ["Authorization": "Bearer stub"],
                                                    authorization: .none))
        #expect(setup.api.requests.first?.headers["authorization"] == nil)
        #expect(setup.tokens.requests.isEmpty)
    }

    @Test func aRefusedTokenIsRefreshedOnceAndTheRequestRepeated() async throws {
        let setup = try await Setup { request, _ in request.headers["authorization"] == "Bearer access-B1" ? .json("{}") : .status(401) }
        defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/a")))
        #expect(setup.api.requests.map { $0.headers["authorization"] } == ["Bearer access-A", "Bearer access-B1"])
        #expect(setup.tokens.requests.count == 1)
    }

    @Test func aSecondRefusalFailsWithoutAnotherRefresh() async throws {
        let setup = try await Setup { _, _ in .status(401) }; defer { setup.stop() }
        await #expect(throws: CloudError(.unauthorized, status: 401, service: .oneDrive)) { _ = try await setup.client.send(CloudRequest(url: setup.url("/a"))) }
        #expect(setup.api.requests.count == 2 && setup.tokens.requests.count == 1)
    }

    @Test func tooManyRequestsWaitForRetryAfter() async throws {
        let setup = try await Setup { _, count in count == 1 ? .status(429, headers: ["Retry-After": "7"]) : .json("{}") }; defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/a")))
        #expect(setup.clock.sleeps == [7] && setup.api.requests.count == 2)
    }

    @Test func tooManyRequestsWithoutRetryAfterBackOffExponentiallyAndGiveUpAfterThreeRetries() async throws {
        let setup = try await Setup { _, count in count <= 2 ? .status(429) : .json("{}") }; defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/a")))
        #expect(setup.clock.sleeps == [1, 2])

        let always = try await Setup { _, _ in .status(429) }; defer { always.stop() }
        await #expect(throws: CloudError(.rateLimited, status: 429, service: .oneDrive)) { _ = try await always.client.send(CloudRequest(url: always.url("/a"))) }
        #expect(always.api.requests.count == 4, "The request and three retries")
        #expect(always.clock.sleeps == [1, 2, 4])
    }

    @Test func anExplicitLongRetryAfterIsHonored() async throws {
        let setup = try await Setup { _, count in count == 1 ? .status(429, headers: ["Retry-After": "999"]) : .status(200) }
        defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/a")))
        #expect(setup.clock.sleeps == [999] && setup.api.requests.count == 2)
    }

    @Test func retryAfterAlsoReadsAnHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_445_412_480 - 30)   // 30 seconds before Wed, 21 Oct 2015 07:28:00 GMT
        let response = CloudHTTPResponse(status: 429, headers: ["retry-after": "Wed, 21 Oct 2015 07:28:00 GMT"], data: Data())
        #expect(CloudHTTPClient.retryAfter(response, now: now) == 30)
        #expect(CloudHTTPClient.retryAfter(CloudHTTPResponse(status: 429, headers: ["retry-after": "soon"], data: Data()), now: now) == nil)
        #expect(CloudHTTPClient.retryAfter(CloudHTTPResponse(status: 429, headers: ["retry-after": "-5"], data: Data()), now: now) == nil)
    }

    @Test func googleRateLimitReasonsOn403AreRetriedOtherReasonsAreNot() async throws {
        let limited = #"{"error":{"code":403,"errors":[{"domain":"usageLimits","reason":"userRateLimitExceeded"}]}}"#
        let setup = try await Setup(service: .googleDrive) { _, count in count == 1 ? .json(limited, status: 403) : .json("{}") }; defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/a")))
        #expect(setup.clock.sleeps == [1])

        let forbidden = #"{"error":{"code":403,"errors":[{"reason":"insufficientFilePermissions"}]}}"#
        let other = try await Setup(service: .googleDrive) { _, _ in .json(forbidden, status: 403) }; defer { other.stop() }
        await #expect(throws: CloudError(.forbidden, status: 403, service: .googleDrive, filePermissionDenied: true)) { _ = try await other.client.send(CloudRequest(url: other.url("/a"))) }
        #expect(other.api.requests.count == 1)

        let details = #"{"error":{"code":403,"details":[{"reason":"rateLimitExceeded"}]}}"#
        let newer = try await Setup(service: .googleDrive) { _, count in count == 1 ? .json(details, status: 403) : .json("{}") }; defer { newer.stop() }
        _ = try await newer.client.send(CloudRequest(url: newer.url("/a")))
        #expect(newer.api.requests.count == 2)

        let always = try await Setup(service: .googleDrive) { _, _ in .json(limited, status: 403) }; defer { always.stop() }
        await #expect(throws: CloudError(.rateLimited, status: 403, service: .googleDrive)) {
            _ = try await always.client.send(CloudRequest(url: always.url("/a")))
        }
        #expect(always.api.requests.count == 4)

        let oneDrive = try await Setup { _, _ in .json(limited, status: 403) }; defer { oneDrive.stop() }
        await #expect(throws: CloudError(.forbidden, status: 403, service: .oneDrive)) {
            _ = try await oneDrive.client.send(CloudRequest(url: oneDrive.url("/a")))
        }
        #expect(oneDrive.api.requests.count == 1)
    }

    @Test func aCrossOriginRedirectIsRefusedAndNeverFollowed() async throws {
        let other = try await CloudStubServer.start { _, _ in .json("{}") }; defer { other.stop() }
        let target = other.address + "/x"
        let setup = try await Setup { _, _ in .status(302, headers: ["Location": target]) }; defer { setup.stop() }
        await #expect(throws: CloudError(.redirectRefused, service: .oneDrive)) { _ = try await setup.client.send(CloudRequest(url: setup.url("/a"))) }
        #expect(other.requests.isEmpty)
    }

    @Test func aSameOriginRedirectIsFollowedWithTheToken() async throws {
        let setup = try await Setup { request, _ in request.path == "/a" ? .status(302, headers: ["Location": "/b"]) : .json("{}") }; defer { setup.stop() }
        _ = try await setup.client.send(CloudRequest(url: setup.url("/a")))
        #expect(setup.api.requests.map(\.path) == ["/a", "/b"])
        #expect(setup.api.requests.last?.headers["authorization"] == "Bearer access-A")
    }

    @Test func theTokenIsRemovedBeforeARedirectToAnotherOrigin() {
        var next = URLRequest(url: URL(string: "https://download.example.invalid/file")!)
        next.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let origin = URL(string: "https://api.example.invalid/item")!
        #expect(CloudHTTPClient.strippingCredentialsAcrossOrigins(next, from: origin).value(forHTTPHeaderField: "Authorization") == nil)
        let same = URLRequest(url: URL(string: "https://api.example.invalid/other")!)
        var kept = same; kept.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        #expect(CloudHTTPClient.strippingCredentialsAcrossOrigins(kept, from: origin).value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func anOversizedBodyIsRefused() async throws {
        let setup = try await Setup { _, _ in CloudStubServer.Reply(status: 200, body: Data(repeating: 65, count: 200_000)) }; defer { setup.stop() }
        await #expect(throws: CloudError(.tooLarge, service: .oneDrive)) {
            _ = try await setup.client.send(CloudRequest(url: setup.url("/big"), maximumBytes: 1_000))
        }
        let ok = try await setup.client.send(CloudRequest(url: setup.url("/big"), maximumBytes: 300_000))
        #expect(ok.data.count == 200_000)
    }

    @Test func boundedTransferKeepsErrorBodiesOptInAndCanDiscardAnIgnoredRange() async throws {
        let body = Data(repeating: 65, count: 200_000)
        let server = try await CloudStubServer.start { request, _ in
            CloudStubServer.Reply(status: request.path == "/range" ? 200 : 400, body: body)
        }
        defer { server.stop() }
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: 5)
        let failedRequest = URLRequest(url: try #require(URL(string: server.address + "/failed")))
        let ordinary = try await BoundedHTTPTransfer(configuration: configuration, maximumBytes: 64).run(failedRequest)
        #expect(ordinary.http.statusCode == 400 && ordinary.data.isEmpty && ordinary.byteCount == 0 && ordinary.sha256.isEmpty)
        let withPrefix = try await BoundedHTTPTransfer(configuration: configuration, maximumBytes: 64, errorBodyLimit: 128)
            .run(failedRequest)
        #expect(withPrefix.http.statusCode == 400 && withPrefix.data == body.prefix(64)
            && withPrefix.byteCount == 64 && withPrefix.sha256.isEmpty)

        var ranged = URLRequest(url: try #require(URL(string: server.address + "/range")))
        ranged.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let ignored = try await BoundedHTTPTransfer(configuration: configuration, maximumBytes: 1, discardBodyForStatuses: [200])
            .run(ranged)
        #expect(ignored.http.statusCode == 200 && ignored.data.isEmpty && ignored.byteCount == 0)
        #expect(server.requests.last?.headers["range"] == "bytes=0-0")
    }

    @Test func errorsNameNoAddressAndNoBody() async throws {
        let setup = try await Setup { _, _ in .json(#"{"error":"BODY-MARKER secret-file-name.mkv"}"#, status: 404) }; defer { setup.stop() }
        var caught: CloudError?
        do { _ = try await setup.client.send(CloudRequest(url: setup.url("/path-marker/item-marker?q=query-marker"))) }
        catch let error as CloudError { caught = error }
        let error = try #require(caught)
        #expect(error.category == .notFound && error.status == 404)
        let port = String(setup.api.port)
        for text in [error.localizedDescription, error.description, String(describing: error), String(reflecting: error), "\(error)"] {
            for marker in ["127.0.0.1", port, "path-marker", "item-marker", "query-marker", "BODY-MARKER", "secret-file-name", "access-A"] {
                #expect(!text.contains(marker), "\(marker) leaked into an error")
            }
        }
        #expect(!error.localizedDescription.isEmpty)
    }

    @Test(arguments: [(401, CloudError.Category.unauthorized), (403, .forbidden), (404, .notFound), (410, .notFound), (500, .server),
                      (503, .server), (400, .rejected), (416, .rejected)])
    func statusesMapToCategories(status: Int, category: CloudError.Category) {
        #expect(CloudError.forStatus(status, service: .oneDrive).category == category)
    }

    @Test func aServiceThatNeedsANewSignInSurfacesThatError() async throws {
        let setup = try await Setup { _, _ in .status(401) }; defer { setup.stop() }
        try await setup.manager.remove()
        await #expect(throws: CloudError(.needsSignIn, service: .oneDrive)) { _ = try await setup.client.send(CloudRequest(url: setup.url("/a"))) }
        #expect(setup.api.requests.isEmpty)
    }
}
