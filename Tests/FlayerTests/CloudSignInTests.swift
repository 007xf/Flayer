import CryptoKit
import Foundation
import Testing
@testable import Flayer

@Suite("Cloud sign-in", .serialized)
struct CloudSignInTests {
    static let tokenAnswer = #"{"token_type":"Bearer","access_token":"stub-access-1","refresh_token":"stub-refresh-1","expires_in":3920,"scope":"stub"}"#

    /// A browser that answers the authorization address like a person who agreed: it calls the redirect address.
    static func agreeing(_ transform: @escaping @Sendable ([String: String]) -> [String: String] = { $0 }) -> FakeCloudBrowser {
        FakeCloudBrowser { url in
            let query = FakeCloudBrowser.query(of: url)
            guard let redirect = query["redirect_uri"], let state = query["state"] else { return }
            let answer = transform(["code": "stub-code-1", "state": state])
            let items = answer.map { CloudForm.escape($0.key) + "=" + CloudForm.escape($0.value) }.joined(separator: "&")
            Task { _ = await CloudTestHTTP.get(redirect + "/?" + items) }
        }
    }

    static func endpoints(token server: CloudStubServer, authorize: CloudStubServer? = nil) -> CloudOAuthEndpoints {
        CloudOAuthEndpoints(authorize: URL(string: (authorize?.address ?? "http://127.0.0.1:9") + "/authorize")!,
                            token: URL(string: server.address + "/token")!)
    }

    static func tokenServer() async throws -> CloudStubServer {
        try await CloudStubServer.start { _, _ in .json(tokenAnswer) }
    }

    static func authorizationServer() async throws -> CloudStubServer {
        try await CloudStubServer.start { request, _ in
            guard request.method == "GET", request.path == "/authorize",
                  let redirect = request.query["redirect_uri"], let address = URL(string: redirect),
                  address.scheme == "http", CloudHTTPClient.isHTTPAddress(address),
                  let state = request.query["state"] else { return .status(400) }
            let callback = redirect + "/?code=stub-code-1&state=" + CloudForm.escape(state)
            return .status(302, headers: ["Location": callback])
        }
    }

    static func followingLocalAuthorization() -> FakeCloudBrowser {
        FakeCloudBrowser { url in Task { _ = await CloudTestHTTP.get(url.absoluteString) } }
    }

    // MARK: PKCE

    @Test func pkceMatchesTheRFCVectorAndHasTheRightShape() {
        // RFC 7636, appendix B.
        #expect(CloudPKCEPair.challenge(forVerifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let pair = CloudPKCEPair.generate()
        #expect((43...128).contains(pair.verifier.count))
        #expect(pair.challenge.count == 43)
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        #expect(pair.verifier.unicodeScalars.allSatisfy(unreserved.contains))
        #expect(pair.challenge.unicodeScalars.allSatisfy(unreserved.contains))
        #expect(pair.challenge == CloudPKCEPair.challenge(forVerifier: pair.verifier))
        #expect(CloudPKCEPair.generate() != pair)
        #expect("\(pair)" == "CloudPKCEPair" && !"\(pair)".contains(pair.verifier))
        #expect(CloudRandom.accountKey().count == 32 && CloudRandom.accountKey() != CloudRandom.accountKey())
        #expect(CloudRandom.state().count >= 22)
    }

    @Test func officialEndpointsAreTheDocumentedOnes() {
        let microsoft = CloudOAuthEndpoints.official(for: .oneDrive)
        #expect(microsoft.authorize.absoluteString == "https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize")
        #expect(microsoft.token.absoluteString == "https://login.microsoftonline.com/consumers/oauth2/v2.0/token")
        let google = CloudOAuthEndpoints.official(for: .googleDrive)
        #expect(google.authorize.absoluteString == "https://accounts.google.com/o/oauth2/v2/auth")
        #expect(google.token.absoluteString == "https://oauth2.googleapis.com/token")
    }

    // MARK: The two flows

    @Test func microsoftFormUsesLocalhostAndNoSecret() async throws {
        let server = try await Self.tokenServer(); defer { server.stop() }
        let authorization = try await Self.authorizationServer(); defer { authorization.stop() }
        let browser = Self.followingLocalAuthorization()
        let configuration = CloudClientConfiguration(oneDriveClientID: "stub-client-m", googleClientID: "stub-client-g",
                                                     googleClientSecret: "ignored")
        let flow = CloudSignInFlow(service: .oneDrive, configuration: configuration,
                                   endpoints: Self.endpoints(token: server, authorize: authorization), browser: browser, timeout: 20)
        let result = try await flow.run()

        let url = try #require(browser.opened.first)
        let query = FakeCloudBrowser.query(of: url)
        #expect(authorization.requests.first?.query == query)
        #expect(query["client_id"] == "stub-client-m" && query["response_type"] == "code")
        #expect(query["scope"] == "Files.Read offline_access")
        #expect(query["code_challenge_method"] == "S256" && query["response_mode"] == "query")
        let redirect = try #require(query["redirect_uri"])
        #expect(redirect.hasPrefix("http://localhost:") && !redirect.contains("?") && !redirect.hasSuffix("/"))
        #expect(UInt16(redirect.dropFirst("http://localhost:".count)) != nil)
        #expect(query["client_secret"] == nil)

        let request = try #require(server.requests.first)
        let form = request.form
        #expect(request.method == "POST" && form["grant_type"] == "authorization_code" && form["code"] == "stub-code-1")
        #expect(form["redirect_uri"] == redirect && form["client_id"] == "stub-client-m")
        #expect(form["client_secret"] == nil)
        let verifier = try #require(form["code_verifier"])
        #expect(CloudPKCEPair.challenge(forVerifier: verifier) == query["code_challenge"])
        #expect(result.grant.accessToken == "stub-access-1" && result.grant.refreshToken == "stub-refresh-1")
        #expect(result.pickedFileIDs.isEmpty)
    }

    @Test(arguments: [true, false])
    func googleFormUsesTheLoopbackAddressAndTheSecretOnlyWhenConfigured(withSecret: Bool) async throws {
        let server = try await Self.tokenServer(); defer { server.stop() }
        let authorization = try await Self.authorizationServer(); defer { authorization.stop() }
        let browser = Self.followingLocalAuthorization()
        let configuration = CloudClientConfiguration(googleClientID: "stub-client-g", googleClientSecret: withSecret ? "stub-secret-g" : nil)
        let flow = CloudSignInFlow(service: .googleDrive, configuration: configuration,
                                   endpoints: Self.endpoints(token: server, authorize: authorization),
                                   browser: browser, timeout: 20)
        _ = try await flow.run()

        let query = FakeCloudBrowser.query(of: try #require(browser.opened.first))
        #expect(authorization.requests.first?.query == query)
        #expect(query["redirect_uri"]?.hasPrefix("http://127.0.0.1:") == true)
        #expect(query["scope"] == "https://www.googleapis.com/auth/drive.file")
        #expect(query["access_type"] == "offline" && query["code_challenge_method"] == "S256")
        #expect(query["client_secret"] == nil)
        let form = try #require(server.requests.first).form
        #expect(form["client_secret"] == (withSecret ? "stub-secret-g" : nil))
        #expect(form["redirect_uri"] == query["redirect_uri"])
    }

    @Test func googlePickerParametersAreSentAndThePickedFilesComeBack() async throws {
        let server = try await Self.tokenServer(); defer { server.stop() }
        let browser = Self.agreeing { var answer = $0; answer["picked_file_ids"] = "id-one,id-two,,id-three"; return answer }
        let flow = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "stub-client-g"),
                                   endpoints: Self.endpoints(token: server), browser: browser, timeout: 20)
        let result = try await flow.run(extraAuthorizeItems: CloudGooglePicker.queryItems() + [
            URLQueryItem(name: "scope", value: "extra"), URLQueryItem(name: "login_hint", value: "extra")
        ])
        let query = FakeCloudBrowser.query(of: try #require(browser.opened.first))
        #expect(query["trigger_onepick"] == "true" && query["prompt"] == "consent" && query["allow_multiple"] == "true")
        #expect(query["mimetypes"]?.contains("video/mp4") == true)
        #expect(query["scope"] == "https://www.googleapis.com/auth/drive.file", "An extra parameter never replaces a fixed one")
        #expect(query["login_hint"] == nil)
        #expect(result.pickedFileIDs == ["id-one", "id-two", "id-three"])
        #expect(CloudGooglePicker.pickedFileIDs(from: [:]).isEmpty)
    }

    // MARK: Refusals

    @Test func aWrongStateIsRefusedAndTheFlowEndsByTimeout() async throws {
        let server = try await Self.tokenServer(); defer { server.stop() }
        let status = CloudLockedBox<Int?>(nil)
        let browser = FakeCloudBrowser { url in
            let query = FakeCloudBrowser.query(of: url)
            guard let redirect = query["redirect_uri"] else { return }
            Task { status.set(await CloudTestHTTP.get(redirect + "/?code=stolen&state=wrong")) }
        }
        let flow = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "stub-client-g"),
                                   endpoints: Self.endpoints(token: server), browser: browser, timeout: 1.5)
        await #expect(throws: CloudSignInFailure.timedOut) { _ = try await flow.run() }
        #expect(status.get() == 400)
        #expect(server.requests.isEmpty, "The code of a refused callback is never exchanged")
    }

    @Test func aWrongCallbackDoesNotUseUpTheListener() async throws {
        let listener = CloudLoopbackListener(expectedState: "right-state", hosts: .ipv4, timeout: 20)
        let port = try await listener.start()
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/favicon.ico") == 404)
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=wrong&code=x") == 400)
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?code=x") == 404)
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=right-state&state=right-state&code=x") == 404, "A repeated state is refused")
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/favicon.ico?state=right-state&code=x") == 404)
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=right-state&code=x&code=y") == 400)
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=right-state&code=the-code") == 200)
        let callback = try await listener.callback()
        #expect(callback.parameters["code"] == "the-code")
    }

    @Test func aSecondCallbackIsRefused() async throws {
        let listener = CloudLoopbackListener(expectedState: "right-state", hosts: .ipv4, timeout: 20)
        let port = try await listener.start()
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=right-state&code=first") == 200)
        let second = await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=right-state&code=second")
        #expect(second != 200, "The listener is closed after the first matching request")
        let callback = try await listener.callback()
        #expect(callback.parameters["code"] == "first")
    }

    @Test func theAnswerPageIsStaticAndLeaksNothing() async throws {
        let listener = CloudLoopbackListener(expectedState: "s", hosts: .ipv4, timeout: 20, pageBody: { "Back <to> Flayer" })
        let port = try await listener.start()
        let url = URL(string: "http://127.0.0.1:\(port)/?state=s&code=secret-code")!
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let (data, response) = try await URLSession(configuration: config).data(from: url)
        let http = try #require(response as? HTTPURLResponse)
        let text = String(decoding: data, as: UTF8.self)
        #expect(http.statusCode == 200 && text.contains("Back &lt;to&gt; Flayer") && !text.contains("secret-code"))
        #expect(http.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer" && http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        _ = try await listener.callback()
    }

    @Test func theFlowTimesOut() async throws {
        let flow = CloudSignInFlow(service: .oneDrive, configuration: CloudClientConfiguration(oneDriveClientID: "stub-client-m"),
                                   browser: FakeCloudBrowser(), timeout: 0.4)
        await #expect(throws: CloudSignInFailure.timedOut) { _ = try await flow.run() }
    }

    @Test func theFlowCanBeCancelled() async throws {
        let firstOpen = AsyncStream<Void>.makeStream()
        var first = firstOpen.stream.makeAsyncIterator()
        let flow = CloudSignInFlow(service: .oneDrive, configuration: CloudClientConfiguration(oneDriveClientID: "stub-client-m"),
                                   browser: FakeCloudBrowser { _ in _ = firstOpen.continuation.yield(()) }, timeout: 60)
        let task = Task {
            defer { firstOpen.continuation.finish() }
            return try await flow.run()
        }
        _ = await first.next()
        flow.cancel()
        await #expect(throws: CloudSignInFailure.cancelled) { _ = try await task.value }

        let secondOpen = AsyncStream<Void>.makeStream()
        var second = secondOpen.stream.makeAsyncIterator()
        let cancelledTask = Task {
            defer { secondOpen.continuation.finish() }
            return try await CloudSignInFlow(service: .oneDrive, configuration: CloudClientConfiguration(oneDriveClientID: "x"),
                                            browser: FakeCloudBrowser { _ in _ = secondOpen.continuation.yield(()) },
                                            timeout: 60).run()
        }
        _ = await second.next()
        cancelledTask.cancel()
        await #expect(throws: CloudSignInFailure.cancelled) { _ = try await cancelledTask.value }
    }

    @Test func aDeniedRedirectEndsWithoutAnExchange() async throws {
        let server = try await Self.tokenServer(); defer { server.stop() }
        let browser = FakeCloudBrowser { url in
            let query = FakeCloudBrowser.query(of: url)
            guard let redirect = query["redirect_uri"], let state = query["state"] else { return }
            Task { _ = await CloudTestHTTP.get(redirect + "/?error=access_denied&state=" + state) }
        }
        let flow = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "stub-client-g"),
                                   endpoints: Self.endpoints(token: server), browser: browser, timeout: 20)
        await #expect(throws: CloudSignInFailure.denied) { _ = try await flow.run() }
        #expect(server.requests.isEmpty)
    }

    @Test func theTokenEndpointFailingEndsInTheRightReason() async throws {
        let refused = try await CloudStubServer.start { _, _ in .json(#"{"error":"invalid_grant"}"#, status: 400) }
        defer { refused.stop() }
        let flow = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "g"),
                                   endpoints: Self.endpoints(token: refused), browser: Self.agreeing(), timeout: 20)
        await #expect(throws: CloudSignInFailure.denied) { _ = try await flow.run() }

        let broken = try await CloudStubServer.start { _, _ in .status(503) }
        defer { broken.stop() }
        let flow2 = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "g"),
                                    endpoints: Self.endpoints(token: broken), browser: Self.agreeing(), timeout: 20)
        await #expect(throws: CloudSignInFailure.network) { _ = try await flow2.run() }

        // No refresh token: the account could not stay signed in.
        let noRefresh = try await CloudStubServer.start { _, _ in .json(#"{"access_token":"a","expires_in":3600}"#) }
        defer { noRefresh.stop() }
        let flow3 = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "g"),
                                    endpoints: Self.endpoints(token: noRefresh), browser: Self.agreeing(), timeout: 20)
        await #expect(throws: CloudSignInFailure.denied) { _ = try await flow3.run() }

        let picker = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(googleClientID: "g"),
                                    endpoints: Self.endpoints(token: noRefresh), browser: Self.agreeing(), timeout: 20)
        let existing = try await picker.run(extraAuthorizeItems: CloudGooglePicker.queryItems(), requiresRefreshToken: false)
        #expect(existing.grant.refreshToken == nil)
    }

    @Test func aBrowserThatCannotOpenAndAMissingClientEndTheFlow() async throws {
        let flow = CloudSignInFlow(service: .oneDrive, configuration: CloudClientConfiguration(oneDriveClientID: "m"),
                                   browser: FakeCloudBrowser(result: false), timeout: 20)
        await #expect(throws: CloudSignInFailure.denied) { _ = try await flow.run() }
        let none = CloudSignInFlow(service: .googleDrive, configuration: CloudClientConfiguration(oneDriveClientID: "m"), browser: FakeCloudBrowser())
        await #expect(throws: CloudError(.notConfigured, service: .googleDrive)) { _ = try await none.run() }
    }

    // MARK: The listener

    @Test(arguments: ["127.0.0.1", "[::1]"])
    func theListenerIsReachableOnBothLoopbackAddresses(host: String) async throws {
        let listener = CloudLoopbackListener(expectedState: "s", hosts: .ipv4AndIPv6, timeout: 20)
        let port = try await listener.start()
        #expect(await CloudTestHTTP.get("http://\(host):\(port)/?state=s&code=via-\(host.count)") == 200)
        let callback = try await listener.callback()
        #expect(callback.parameters["code"] == "via-\(host.count)")
    }

    @Test func theIPv4OnlyListenerDoesNotAnswerOnIPv6() async throws {
        let listener = CloudLoopbackListener(expectedState: "s", hosts: .ipv4, timeout: 0.8)
        let port = try await listener.start()
        #expect(await CloudTestHTTP.get("http://[::1]:\(port)/?state=s&code=x") == nil)
        await #expect(throws: CloudSignInFailure.timedOut) { _ = try await listener.callback() }
    }

    @Test func aListenerThatIsCancelledOrTimedOutStopsAnswering() async throws {
        let listener = CloudLoopbackListener(expectedState: "s", hosts: .ipv4, timeout: 20)
        let port = try await listener.start()
        listener.cancel()
        await #expect(throws: CloudSignInFailure.cancelled) { _ = try await listener.callback() }
        #expect(await CloudTestHTTP.get("http://127.0.0.1:\(port)/?state=s&code=x") == nil)
    }
}

final class CloudLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ new: Value) { lock.lock(); value = new; lock.unlock() }
}
