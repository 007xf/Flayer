import Foundation
import Security
import Testing
@testable import Flayer

private final class PanFixtureVault: VodPanSouTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [VodPanSouEndpoint: VodPanSouToken] = [:]
    private var visits = 0
    private var denyDelete = false
    func forbidDeletion() { lock.withLock { denyDelete = true } }
    var reads: Int { lock.withLock { visits } }
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
        lock.withLock { visits += 1; return tokens[endpoint] }
    }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {
        try lock.withLock {
            if token == nil && denyDelete { throw VodPanSouError.credentialUnavailable }
            tokens[endpoint] = token
        }
    }
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {
        lock.withLock { if tokens[endpoint] == rejected { tokens[endpoint] = nil } }
    }
}

private final class PanKeychainBackend: TranslationCredentialBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String:Data] = [:]
    func readData(service:String,account:String) -> (OSStatus,Data?) {
        lock.withLock { values[account].map { (errSecSuccess,$0) } ?? (errSecItemNotFound,nil) }
    }
    func readAttributes(service:String,account:String) -> OSStatus {
        lock.withLock { values[account] == nil ? errSecItemNotFound : errSecSuccess }
    }
    func write(_ data:Data,service:String,account:String) -> OSStatus { lock.withLock { values[account] = data; return errSecSuccess } }
    func delete(service:String,account:String) -> OSStatus { lock.withLock { values[account] = nil; return errSecSuccess } }
    var snapshot: [String:Data] { lock.withLock { values } }
}

private final class PanGateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: VodPanSouGate = .init(masterEnabled: true, featureEnabled: true)
    private var t: Double = 1_750_000_000
    func gate() -> VodPanSouGate { lock.withLock { value } }
    func set(_ m: Bool, _ f: Bool) { lock.withLock { value = .init(masterEnabled: m, featureEnabled: f) } }
    func now() -> Date { lock.withLock { Date(timeIntervalSince1970: t) } }
    func advance(_ seconds: Double) { lock.withLock { t += seconds } }
}

private actor PanFixtureWriter: VodPanSouAuthorizedWriter {
    private(set) var calls: [VodPanSouSaveRequest] = []
    var next: Result<VodPanSouSavedShare, any Error>?
    var loseNextAcknowledgement = false
    func loseAcknowledgement() { loseNextAcknowledgement = true }
    func configure(_ result: Result<VodPanSouSavedShare, any Error>?) { next = result }
    func save(_ request: VodPanSouSaveRequest) async throws -> VodPanSouSavedShare {
        calls.append(request)
        if loseNextAcknowledgement { loseNextAcknowledgement = false; throw URLError(.networkConnectionLost) }
        let dest = request.destination
        return try next?.get() ?? .fixture(accountID: dest.accountID, folderID: dest.folderID, paths: [dest.pathPrefix + "fixture.mkv"])
    }
}

private extension VodPanSouSavedShare {
    static func fixture(accountID: String, folderID: String, paths: [String], skipped: Int = 0, listing: Listing = .complete) -> Self {
        .init(accountID: accountID, destinationFolderID: folderID, items: paths.map { .init(path: $0, sizeBytes: 1, isVideo: true) },
              skippedItems: skipped, listing: listing, directoryRefreshed: true)
    }
}

private actor PanSuspendedTransport: VodPanSouTransporting {
    private var pending: [CheckedContinuation<VodPanSouReply, Error>] = []
    private var arrivals: [CheckedContinuation<Void,Never>] = []
    private var reached = 0
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        try await withCheckedThrowingContinuation { continuation in
            pending.append(continuation); reached += 1
            if !arrivals.isEmpty { arrivals.removeFirst().resume() }
        }
    }
    func wait(for n: Int) async {
        while reached < n { await withCheckedContinuation { arrivals.append($0) } }
    }
    func release(_ index: Int, _ status: Int, _ json: String) {
        pending.remove(at: index).resume(returning: .init(status: status, data: Data(json.utf8)))
    }
}

@Suite("PanSou user instance: scoped reads, auth and one-use write consent", .serialized)
struct VodPanSouClientTests {
    private let enabled: @Sendable () -> VodPanSouGate = { .init(masterEnabled: true, featureEnabled: true) }
    private static let sample = "https://pan.quark.cn/s/syntheticA"
    private static let second = "https://pan.quark.cn/s/syntheticB"
    private static let token = "fixture.only.jwt"
    private static let searchRow = #"{"code":0,"data":{"total":1,"merged_by_type":{"quark":[{"url":"https://pan.quark.cn/s/syntheticA","note":"Fixture","password":"only"}]}}}"#

    @Test func endpointConfigurationContainsOnlyCanonicalOriginAndValidatedPrefix() throws {
        let e = try VodPanSouEndpoint("https://SERVICE.invalid:443/reverse/pan/")
        #expect(e.baseURL.absoluteString == "https://service.invalid/reverse/pan")
        #expect(try JSONDecoder().decode(VodPanSouEndpoint.self, from: JSONEncoder().encode(e)) == e)
        #expect(try VodPanSouEndpoint("http://127.0.0.1:8765/").baseURL.port == 8765)
        #expect(try VodPanSouEndpoint("http://[::1]:8765/").baseURL.port == 8765)
        let localName = try VodPanSouEndpoint("http://LOCALHOST:8765/")
        #expect(localName.baseURL.absoluteString == "http://127.0.0.1:8765")
        for bad in ["http://service.invalid", "http://localhost.invalid:8800", "https://user:pw@service.invalid",
                    "https://service.invalid/api?token=secret", "https://service.invalid/path#frag",
                    "https://service.invalid/%2e%2e/other", "https://service.invalid/a/../other",
                    "https://service.invalid/a//b", "file:///private/tmp", "https://service.invalid:65536"] {
            #expect(throws: VodPanSouError.invalidEndpoint) { try VodPanSouEndpoint(bad) }
            let encoded = try JSONSerialization.data(withJSONObject: ["baseURL":bad])
            #expect(throws: VodPanSouError.invalidEndpoint) { try JSONDecoder().decode(VodPanSouEndpoint.self, from: encoded) }
        }
    }

    @Test func productionVaultAdapterOnFakeKeychainScopesAndStoresOnlyJWTAndExpiry() async throws {
        let backend = PanKeychainBackend()
        let keychain = VodPanSouKeychain(storage:.init(service:"fixture-" + UUID().uuidString,backend:backend))
        let server = try LoopbackHTTPServer { _ in .json(["token":Self.token,"expires_at":4_000_000_000]) }
        let base = try await server.start(); defer { server.stop() }
        let endpoint = try VodPanSouEndpoint(base.absoluteString + "/one"), other = try VodPanSouEndpoint(base.absoluteString + "/two")
        let c = VodPanSouClient(endpoint:endpoint,gate:enabled,vault:keychain)
        try await c.login(username:"fixture-user", password:"not-stored")
        let raw = try #require(backend.snapshot.values.first)
        let fields = try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
        #expect(Set(fields.keys) == ["bearer","expiresAt"] && fields["bearer"] as? String == Self.token)
        #expect(backend.snapshot.keys.first?.count == 64 && !String(decoding:raw,as:UTF8.self).contains("not-stored"))
        #expect(try keychain.read(for:other) == nil)
        try keychain.remove(.init(bearer:"older.jwt",expiresAt:20),for:endpoint)
        #expect(try keychain.read(for:endpoint)?.bearer == Self.token)
        try await c.logout()
        #expect(backend.snapshot.isEmpty)
    }

    @Test func failedKeychainRemovalStillLogsOutInMemory() async throws {
        let vault = PanFixtureVault()
        let server = try LoopbackHTTPServer { _ in .json(["token":Self.token,"expires_at":4_000_000_000]) }
        let endpoint = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let c = VodPanSouClient(endpoint:endpoint,gate:enabled,vault:vault)
        try await c.login(username:"user",password:"fixture")
        vault.forbidDeletion()
        await #expect(throws: VodPanSouError.credentialUnavailable) { try await c.logout() }
        await #expect(throws: VodPanSouError.unauthenticated) { try await c.search(title:"do not reuse rejected credentials") }
        #expect(server.requests.count == 1)
    }

    @Test func canonicalSharesOnlyAndNoSecretInIntrospection() throws {
        let share = try #require(VodPanSouShare("https://pan.quark.cn:443/s/syntheticA?pwd=abcd&tracking=drop#fragment", extractionCode: "abcd"))
        #expect(share.url.absoluteString == Self.sample && share.extractionCode == "abcd")
        #expect(VodPanSouShare(Self.sample + "/", extractionCode: nil)?.url.absoluteString == Self.sample)
        #expect(Mirror(reflecting: share).children.isEmpty)
        #expect(!String(reflecting: share).contains("abcd"))
        let t = VodPanSouToken(bearer: "secret.value", expiresAt: 100)
        #expect(Mirror(reflecting: t).children.isEmpty && !String(reflecting: t).contains(t.bearer))
        for u in ["http://pan.quark.cn/s/a", "https://pan.quark.cn.evil.invalid/s/a", "https://u@pan.quark.cn/s/a",
                  "https://pan.quark.cn:444/s/a", "https://pan.quark.cn/s/a%2Fb", "https://pan.quark.cn/s/..",
                  "https://pan.quark.cn/api/s/a", "https://pan.quark.cn/s/a?pwd=x&password=y"] {
            #expect(VodPanSouShare(u, extractionCode: nil) == nil)
        }
        #expect(VodPanSouShare(Self.sample + "?pwd=abcd", extractionCode: "different") == nil)
    }

    @Test func defaultAndEachDisabledGatePerformNoIOEvenForHealthAndLogin() async throws {
        let server = try LoopbackHTTPServer { _ in .json(["status":"ok"]) }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let vault = PanFixtureVault(), gates = PanGateClock()
        let a = VodPanSouClient(endpoint: e, vault: vault)
        await #expect(throws: VodPanSouError.disabled) { try await a.health() }
        let b = VodPanSouClient(endpoint: e, gate: { gates.gate() }, vault: vault)
        for pair in [(false,true),(true,false),(false,false)] {
            gates.set(pair.0,pair.1)
            await #expect(throws: VodPanSouError.disabled) { try await b.search(title: "Fixture") }
            await #expect(throws: VodPanSouError.disabled) { try await b.login(username: "fixture", password: "private") }
            await #expect(throws: VodPanSouError.disabled) { try await b.checkVisible([]) }
        }
        #expect(server.requests.isEmpty && vault.reads == 0)
    }

    @Test func publishedWireContractsAndFilterDedupeViaRealLoopback() async throws {
        let server = try LoopbackHTTPServer { req in
            switch req.path {
            case "/reverse/api/health": return .json(["status":"ok","auth_enabled":true])
            case "/reverse/api/auth/login": return .json(["token":Self.token,"username":"fixture","expires_at":1_750_000_600])
            case "/reverse/api/search":
                let rows: [[String: Any]] = [
                    ["url": Self.sample + "?pwd=ab12&tracking=dropped", "note":"Fixture FULL 大小：3.5 GiB", "source":"self:fixture", "datetime":"2025-06-01T01:02:03.111Z"],
                    ["url":Self.sample,"note":"Fixture full repeated"],
                    ["url":Self.second,"note":"Fixture FULL trailer"],
                    ["url":"https://other.invalid/s/x","note":"Fixture FULL"],
                    ["url":"https://pan.quark.cn/s/solo","note":"1080p"],
                    ["url":"https://pan.quark.cn/s/size","note":"Fixture full", "size_bytes":9876,"datetime":"0001-01-01T00:00:00Z"]
                ]
                return .json(["code":0, "data":["total":7,"merged_by_type":["quark":rows, "other":[["url":Self.second,"note":"full"]]]]])
            case "/reverse/api/check/links":
                return .json(["results":[["disk_type":"quark","url":Self.sample,"normalized_url":"https://ignored.invalid","state":"bad","checked_at":1_750_000_000_000,"expires_at":1_750_000_060_000],
                                         ["disk_type":"other","url":"https://pan.quark.cn/s/size","state":"bad"],
                                         ["disk_type":"quark","url":"https://unrequested.invalid","state":"ok"]]])
            default: return .notFound
            }
        }
        let base = try await server.start(); defer { server.stop() }
        let e = try VodPanSouEndpoint(base.absoluteString + "/reverse"), vault = PanFixtureVault(), clock = PanGateClock()
        let client = VodPanSouClient(endpoint: e, gate: enabled, vault: vault, now: { clock.now() })
        #expect(try await client.health().authenticationEnabled == true)
        await #expect(throws: VodPanSouError.unauthenticated) { try await client.search(title:"Fixture") }
        try await client.login(username:"fixture", password:"private-input-only")
        let page = try await client.search(title:" Fixture ", filter:.init(include:[" FULL ","full"],exclude:["trailer"]))
        #expect(page.results.map(\.id.absoluteString) == [Self.sample, "https://pan.quark.cn/s/size"] && !page.truncated)
        #expect(page.results.first?.source == "self:fixture" && page.results.first?.sourceDate != nil && page.results.first?.sizeText == "3.5 GiB")
        #expect(page.results.last?.sizeBytes == 9876 && page.results.last?.sourceDate == nil)
        let checks = try await client.checkVisible(page.results + page.results)
        #expect(checks.map(\.state) == [.bad,.uncertain] && checks.first?.checkedAt == clock.now())
        #expect(server.requests.map(\.path) == ["/reverse/api/health","/reverse/api/auth/login","/reverse/api/search","/reverse/api/check/links"])
        #expect(server.requests.map(\.method) == ["GET","POST","POST","POST"])
        #expect(server.requests[0].header("Authorization") == nil && server.requests[1].header("Authorization") == nil)
        #expect(server.requests[2].header("Authorization") == "Bearer " + Self.token)
        #expect(server.requests.allSatisfy { $0.header("Cookie") == nil && $0.query.isEmpty })
        let body = try #require(JSONSerialization.jsonObject(with:server.requests[2].body) as? [String:Any])
        #expect(Set(body.keys) == ["kw","res","cloud_types","filter"])
        #expect(body["kw"] as? String == "Fixture" && body["res"] as? String == "merge" && body["cloud_types"] as? [String] == ["quark"])
        #expect(body["filter"] as? [String:[String]] == ["include":["FULL"],"exclude":["trailer"]])
        let checkBody = try #require(JSONSerialization.jsonObject(with:server.requests[3].body) as? [String:Any])
        #expect(Set(checkBody.keys) == ["items"])
        let rows = try #require(checkBody["items"] as? [[String:String]])
        #expect(rows.count == 2 && rows[0] == ["disk_type":"quark","url":Self.sample,"password":"ab12"])
        let before = server.requests.count
        try await client.logout()
        let loggedOut = try vault.read(for:e)
        #expect(server.requests.count == before && loggedOut == nil)
        await #expect(throws: VodPanSouError.staleSession) { try await client.checkVisible(page.results) }
    }

    @Test func expiryRejectionAndNoCleartextFallbackAcrossInstances() async throws {
        let clock = PanGateClock(), store = PanFixtureVault()
        let server = try LoopbackHTTPServer { req in
            if req.path.hasSuffix("/login") { return .json(["token":Self.token,"expires_at":1_750_000_005]) }
            return .unauthorized
        }
        let base = try await server.start(); defer { server.stop() }
        let one = try VodPanSouEndpoint(base.absoluteString + "/one"), two = try VodPanSouEndpoint(base.absoluteString + "/two")
        let c = VodPanSouClient(endpoint:one,gate:enabled,vault:store,now:{clock.now()})
        let separate = VodPanSouClient(endpoint:two,gate:enabled,vault:store,now:{clock.now()})
        try await c.login(username:"fixture",password:"test")
        await #expect(throws: VodPanSouError.unauthenticated) { try await separate.search(title:"not forwarded") }
        #expect(server.requests.last?.header("authorization") == nil)
        await #expect(throws: VodPanSouError.unauthenticated) { try await c.search(title:"stale") }
        #expect(server.requests.last?.header("authorization") == "Bearer " + Self.token)
        #expect(try store.read(for: one) == nil)
        let count = server.requests.count
        await #expect(throws: VodPanSouError.unauthenticated) { try await c.search(title:"no auto-retry") }
        #expect(server.requests.count == count)
        try await c.login(username:"fixture",password:"test")
        let reopened = VodPanSouClient(endpoint:one,gate:enabled,vault:store,now:{clock.now()})
        clock.advance(5)
        let before = server.requests.count
        await #expect(throws: VodPanSouError.unauthenticated) { try await reopened.search(title:"expired") }
        let expired = try store.read(for:one)
        #expect(server.requests.count == before && expired == nil)
    }

    @Test func transportRefusesCredentialRedirectsAndStreamingOversize() async throws {
        let destination = try LoopbackHTTPServer { _ in .json(["status":"ok"]) }
        let target = try await destination.start().appendingPathComponent("wrong"); defer { destination.stop() }
        let source = try LoopbackHTTPServer { _ in .redirect(target.absoluteString, status: 307) }
        let e = try await VodPanSouEndpoint(source.start().absoluteString); defer { source.stop() }
        let vault = PanFixtureVault()
        let c = VodPanSouClient(endpoint:e, gate:enabled, vault:vault)
        await #expect(throws: VodPanSouError.redirectRefused) { try await c.login(username:"fixture",password:"not-forwarded") }
        try vault.set(.init(bearer:Self.token,expiresAt:4_000_000_000),for:e)
        await #expect(throws: VodPanSouError.redirectRefused) { try await c.search(title:"fixture") }
        #expect(destination.requests.isEmpty && source.requests.count == 2)
        source.setRoute { _ in .init(headers:["Content-Type":"application/json"],body:Data(repeating:0x41,count:(1<<20)+1),chunked:true) }
        await #expect(throws: VodPanSouError.responseTooLarge) { try await c.search(title:"fixture") }
        source.setRoute { _ in .json(["error":"private server text must not enter UI errors"],status:429) }
        await #expect(throws: VodPanSouError.rateLimited) { try await c.search(title:"fixture") }
        source.setRoute { _ in .text("not json") }
        await #expect(throws: VodPanSouError.invalidResponse) { try await c.search(title:"fixture") }
    }

    @Test func checkStatesAreDistinctAndOldServerCanStillSearch() async throws {
        let server = try LoopbackHTTPServer { req in
            if req.path.hasSuffix("check/links") { return .notFound }
            return .text(Self.searchRow, type:"application/json")
        }
        let c = try await VodPanSouClient(endpoint: VodPanSouEndpoint(server.start().absoluteString), gate:enabled,vault:PanFixtureVault())
        defer { server.stop() }
        let first = try #require(try await c.search(title:"Fixture").results.first)
        #expect(try await c.checkVisible([first]).first?.state == .unsupported)
        #expect(try await c.search(title:"still available").results.count == 1)
        let raw = ["ok","bad","locked","unsupported","uncertain","future-value","missing","duplicate"]
        let urls = raw.map { URL(string:"https://pan.quark.cn/s/" + $0)! }
        var rows = Array(zip(raw,urls).prefix(6)).map { ["url":$0.1.absoluteString,"disk_type":"quark","state":$0.0] }
        rows.append(["url":urls[7].absoluteString,"disk_type":"quark","state":"ok"])
        rows.append(["url":urls[7].absoluteString,"disk_type":"quark","state":"bad"])
        #expect(try VodPanSouParsing.checks(["results":rows], requested:urls).map(\.state) ==
                [.ok,.bad,.locked,.unsupported,.uncertain,.uncertain,.uncertain,.uncertain])
    }

    @Test func parsePublishedEmptyShapesBoundsAndNeverInventSize() throws {
        let id = UUID()
        func page(_ json:[String:Any], _ limit:Int=10) throws -> VodPanSouPage {
            try VodPanSouParsing.page(json,query:"Fixture",filter:.init(),limit:limit,session:id)
        }
        #expect(try page(["code":0,"data":["total":0]]).results.isEmpty)
        #expect(try page(["total":0,"merged_by_type":[:]]).results.isEmpty)
        #expect(throws: VodPanSouError.invalidResponse) { try page(["code":false,"data":["total":0]]) }
        #expect(throws: VodPanSouError.invalidResponse) { try page(["code":5,"data":["total":0]]) }
        #expect(throws: VodPanSouError.invalidResponse) { try page(["total":2]) }
        let rows = (0..<1001).map { ["url":"https://pan.quark.cn/s/id\($0)", "note":"1080p 24fps"] }
        let capped = try page(["merged_by_type":["quark":rows]],2)
        #expect(capped.truncated && capped.results.count == 2 && capped.results.allSatisfy { $0.sizeBytes == nil && $0.sizeText == nil })
        let exact = try page(["merged_by_type":["quark":Array(rows.prefix(2))]],2)
        #expect(!exact.truncated)
        let explicitSize = try page(["merged_by_type":["quark":[["url":Self.sample, "note":"", "size":"1.5 GB"]]]])
        #expect(explicitSize.results.first?.sizeText == "1.5 GB" && explicitSize.results.first?.title == "Fixture")
        #expect(throws: VodPanSouError.invalidInput) { try VodPanSouFilter(include:Array(repeating:"a",count:13)).normalized() }
    }

    // These instructions must survive localization: an unknown write outcome is not permission to retry.
    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func transferWarningsAndHTTPStatusUseTheSelectedLanguage(language: FlayerL10n.Language) throws {
        let table = FlayerL10n.table(for: language)
        let readOnly = try #require(table["当前夸克连接只读，不支持转存"])
        let unknown = try #require(table["无法确认是否已保存，请到网盘查看"])
        let server = try #require(table["服务返回错误（HTTP %@）"])
        #expect(readOnly != unknown)
        #expect(FlayerL10n.placeholderCount(server) == 1)
        FlayerL10n.$override.withValue(language) {
            #expect(VodPanSouError.unsupportedWrite.errorDescription == readOnly)
            #expect(VodPanSouError.writeOutcomeUnknown.errorDescription == unknown)
            #expect(VodPanSouError.server(429).errorDescription == String(format: server, "429" as NSString))
        }
    }

    @Test func unsupportedReadOnlyWriterAndGranularTransferErrors() async throws {
        let server = try LoopbackHTTPServer { _ in .text(Self.searchRow,type:"application/json") }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let vault = PanFixtureVault(), clock = PanGateClock()
        let dest = try VodPanSouDestination(accountID:"account-Fixture",folderID:"id-Movies",folderPath:"/影视")
        let noWriter = VodPanSouClient(endpoint:e,gate:enabled,vault:vault,now:{clock.now()})
        let noSelection = try #require(try await noWriter.search(title:"Fixture").results.first)
        #expect(await noWriter.transferCapability() == .readOnly)
        await #expect(throws: VodPanSouError.unsupportedWrite) { try await noWriter.prepareTransfer(noSelection,to:dest) }
        let writer = PanFixtureWriter()
        let c = VodPanSouClient(endpoint:e,gate:enabled,vault:vault,writer:writer,now:{clock.now()})
        await #expect(throws: VodPanSouError.staleSession) { try await c.prepareTransfer(noSelection,to:dest) }
        let sel = try #require(try await c.search(title:"Fixture").results.first)
        for error in [VodPanSouError.invalidLink,.noSpace,.unauthenticated,.network,.writeOutcomeUnknown] {
            await writer.configure(.failure(error))
            let intent = try await c.prepareTransfer(sel,to:dest)
            await #expect(throws: error) { try await c.transferAfterUserConfirmation(intent,reviewedShare:sel.id,reviewedDestination:dest) }
            await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(intent,reviewedShare:sel.id,reviewedDestination:dest) }
        }
        await writer.configure(.success(.fixture(accountID:"different",folderID:dest.folderID,paths:["/影视/file"])))
        let a = try await c.prepareTransfer(sel,to:dest)
        await #expect(throws: VodPanSouError.writeOutcomeUnknown) { try await c.transferAfterUserConfirmation(a,reviewedShare:sel.id,reviewedDestination:dest) }
        await writer.configure(.success(.fixture(accountID:dest.accountID,folderID:dest.folderID,paths:["/影视2/file"])))
        let b = try await c.prepareTransfer(sel,to:dest)
        await #expect(throws: VodPanSouError.writeOutcomeUnknown) { try await c.transferAfterUserConfirmation(b,reviewedShare:sel.id,reviewedDestination:dest) }
        await writer.loseAcknowledgement()
        let lost = try await c.prepareTransfer(sel,to:dest)
        await #expect(throws: VodPanSouError.writeOutcomeUnknown) { try await c.transferAfterUserConfirmation(lost,reviewedShare:sel.id,reviewedDestination:dest) }
        await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(lost,reviewedShare:sel.id,reviewedDestination:dest) }
        #expect(await writer.calls.count == 8 && server.requests.count == 2)
    }

    @Test func noticeConfirmationBindsSelectionFolderExpiryAndSingleUseUnderDoubleTap() async throws {
        let server = try LoopbackHTTPServer { _ in .text(Self.searchRow,type:"application/json") }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let vault = PanFixtureVault(), clock = PanGateClock(), writer = PanFixtureWriter()
        let c = VodPanSouClient(endpoint:e,gate:{clock.gate()},vault:vault,writer:writer,now:{clock.now()})
        let s = try #require(try await c.search(title:"Fixture").results.first)
        let dest = try VodPanSouDestination(accountID:"user",folderID:"folder-1",folderPath:"/Movies")
        let other = try VodPanSouDestination(accountID:"differentUser",folderID:"folder-1",folderPath:"/Movies")
        #expect(try VodPanSouDestination(accountID:"u",folderID:"f",folderPath:"/100% Movies").folderPath == "/100% Movies")
        for badPath in ["relative","/foo/../escape","//share","/sub/","/foo%2fwrong"] {
            #expect(throws: VodPanSouError.invalidDestination) { try VodPanSouDestination(accountID:"u",folderID:"f",folderPath:badPath) }
        }
        let mismatch = try await c.prepareTransfer(s,to:dest)
        await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(mismatch,reviewedShare:s.id,reviewedDestination:other) }
        let link = try await c.prepareTransfer(s,to:dest)
        await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(link,reviewedShare:URL(string:Self.second)!,reviewedDestination:dest) }
        let elapsed = try await c.prepareTransfer(s,to:dest); clock.advance(60)
        await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(elapsed,reviewedShare:s.id,reviewedDestination:dest) }
        #expect(await writer.calls.isEmpty)
        let once = try await c.prepareTransfer(s,to:dest)
        let taskA = Task { try? await c.transferAfterUserConfirmation(once,reviewedShare:s.id,reviewedDestination:dest) }
        let taskB = Task { try? await c.transferAfterUserConfirmation(once,reviewedShare:s.id,reviewedDestination:dest) }
        let (savedA,savedB) = await (taskA.value,taskB.value)
        #expect([savedA,savedB].compactMap { $0 }.flatMap(\.items).map(\.path) == ["/Movies/fixture.mkv"])
        let calls = await writer.calls
        #expect(calls.count == 1 && calls.first?.share.extractionCode == "only" && calls.first?.destination == dest)
        let revoked = try await c.prepareTransfer(s,to:dest)
        await c.deactivate()
        await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(revoked,reviewedShare:s.id,reviewedDestination:dest) }
        #expect(server.requests.count == 1)
    }

    /// The writer's answer is believed only if every file lies in the confirmed folder of the confirmed account.
    @Test func everyReturnedFileIsCheckedAndAnIncompleteListIsStillASave() async throws {
        let server = try LoopbackHTTPServer { _ in .text(Self.searchRow,type:"application/json") }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let writer = PanFixtureWriter()
        let c = VodPanSouClient(endpoint:e,gate:enabled,vault:PanFixtureVault(),writer:writer)
        let s = try #require(try await c.search(title:"Fixture").results.first)
        let dest = try VodPanSouDestination(accountID:"user",folderID:"folder-1",folderPath:"/影视")
        let root = try VodPanSouDestination(accountID:"user",folderID:"0",folderPath:"/")
        func transfer(_ answer: Result<VodPanSouSavedShare, any Error>, to folder: VodPanSouDestination? = nil) async throws -> VodPanSouSavedShare {
            await writer.configure(answer)
            let folder = folder ?? dest, intent = try await c.prepareTransfer(s,to:folder)
            return try await c.transferAfterUserConfirmation(intent,reviewedShare:s.id,reviewedDestination:folder)
        }
        for bad in ["/影视", "/影视/", "/影视2/b.mkv", "/别处/b.mkv", "影视/b.mkv", "/影视/../别处/b.mkv", "/影视/a%2fb.mkv", "/影视/a\u{202E}b.mkv", ""] {
            await #expect(throws: VodPanSouError.writeOutcomeUnknown, "\(bad)") {
                try await transfer(.success(.fixture(accountID:"user",folderID:"folder-1",paths:["/影视/a.mkv",bad,"/影视/c.mkv"])))
            }
        }
        await #expect(throws: VodPanSouError.writeOutcomeUnknown) {
            try await transfer(.success(.fixture(accountID:"user",folderID:"folder-2",paths:["/影视/a.mkv"])))
        }
        await #expect(throws: VodPanSouError.writeOutcomeUnknown, "the folder itself is not a file") {
            try await transfer(.success(.fixture(accountID:"user",folderID:"0",paths:["/"])),to:root)
        }
        let top = VodPanSouSavedShare.fixture(accountID:"user",folderID:"0",paths:["/a.mkv"])
        #expect(try await transfer(.success(top),to:root) == top)
        let whole = VodPanSouSavedShare.fixture(accountID:"user",folderID:"folder-1",paths:["/影视/星环战记/1.mkv","/影视/星环战记/2.mkv"])
        #expect(try await transfer(.success(whole)) == whole)
        for unlisted in [VodPanSouSavedShare.fixture(accountID:"user",folderID:"folder-1",paths:[],listing:.unavailable),
                         .fixture(accountID:"user",folderID:"folder-1",paths:["/影视/a.mkv"],skipped:3,listing:.truncated)] {
            #expect(try await transfer(.success(unlisted)) == unlisted)
        }
    }

    /// A combining mark after a slash or a backslash forms one character with it; Quark goes by the bytes.
    @Test(arguments: ["/\u{301}时轨之门.mkv": true, "/影视/\u{FE0F}时轨之门.mkv": true, "/影视/../\u{301}": false, "/影视/./\u{301}": false,
                      "/影视//\u{301}": false, "/影视\\\u{301}": false, "/影视/a%2F\u{301}": false, "/影视/%2e\u{FE0F}": false, "/影视/100%": true]) func pathsAreReadByteByByte(path: String, isValid: Bool) {
        #expect(VodPanSouDestination.validPath(path) == isValid)
    }

    @Test func aRefusalByQuarkFSKeepsItsReasonAndAnythingElseIsUnknown() async throws {
        let server = try LoopbackHTTPServer { _ in .text(Self.searchRow,type:"application/json") }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let writer = PanFixtureWriter()
        let c = VodPanSouClient(endpoint:e,gate:enabled,vault:PanFixtureVault(),writer:writer)
        let s = try #require(try await c.search(title:"Fixture").results.first)
        let dest = try VodPanSouDestination(accountID:"user",folderID:"0",folderPath:"/")
        for refusal in [QuarkFSSaveError.unavailable(.disabled), .refused(.shareNotSaveable(.nameConflict)), .notSent] {
            await writer.configure(.failure(refusal))
            let intent = try await c.prepareTransfer(s,to:dest)
            await #expect(throws: refusal) { try await c.transferAfterUserConfirmation(intent,reviewedShare:s.id,reviewedDestination:dest) }
        }
        for unclear: any Error in [QuarkFSSaveError.outcomeUnknown, QuarkFSSaveError.noAnswer, CancellationError()] as [any Error] {
            await writer.configure(.failure(unclear))
            let intent = try await c.prepareTransfer(s,to:dest)
            await #expect(throws: VodPanSouError.writeOutcomeUnknown) { try await c.transferAfterUserConfirmation(intent,reviewedShare:s.id,reviewedDestination:dest) }
        }
        await writer.configure(nil)
        let calls = await writer.calls.count, genuine = try await c.prepareTransfer(s,to:dest,expectedTopLevelItems:3)
        let altered = VodPanSouTransferIntent(id:genuine.id,shareURL:genuine.shareURL,title:genuine.title,destination:genuine.destination,
                                              expectedTopLevelItems:nil,expiresAt:genuine.expiresAt)
        await #expect(throws: VodPanSouError.confirmationRequired) { try await c.transferAfterUserConfirmation(altered,reviewedShare:s.id,reviewedDestination:dest) }
        #expect(await writer.calls.count == calls)
        let intent = try await c.prepareTransfer(s,to:dest,expectedTopLevelItems:3)
        _ = try await c.transferAfterUserConfirmation(intent,reviewedShare:s.id,reviewedDestination:dest)
        let last = try #require(await writer.calls.last)
        #expect(last.id == intent.id && last.expectedTopLevelItems == 3 && last.share == s.share && last.destination == dest)
    }

    @Test func checkTTLIsNotShareExpiryAndLatestBadStatePreventsConfirmedWrite() async throws {
        let clock = PanGateClock()
        let server = try LoopbackHTTPServer { req in
            if req.path.hasSuffix("links") { return .json(["results":[["disk_type":"quark","url":Self.sample,"state":"bad",
                                                                       "expires_at":1_750_000_003_000]]]) }
            return .text(Self.searchRow,type:"application/json")
        }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let writer = PanFixtureWriter(), c = VodPanSouClient(endpoint:e,gate:enabled,vault:PanFixtureVault(),writer:writer,now:{clock.now()})
        let s = try #require(try await c.search(title:"Fixture").results.first)
        let dest = try VodPanSouDestination(accountID:"u",folderID:"f",folderPath:"/Movies")
        let intent = try await c.prepareTransfer(s,to:dest)
        let cached = try #require(try await c.checkVisible([s]).first)
        #expect(cached.displayState(at:clock.now()) == .bad)
        await #expect(throws: VodPanSouError.invalidLink) { try await c.transferAfterUserConfirmation(intent,reviewedShare:s.id,reviewedDestination:dest) }
        await #expect(throws: VodPanSouError.invalidLink) { try await c.prepareTransfer(s,to:dest) }
        clock.advance(4)
        #expect(cached.displayState(at:clock.now()) == .uncertain)
        // Upstream expires_at is a cache freshness timestamp, not evidence that a share itself has expired.
        _ = try await c.prepareTransfer(s,to:dest)
        #expect(await writer.calls.isEmpty && server.requests.count == 2)
    }

    @Test func wrongExtractionCodeDoesNotBlockCorrectedCodeForSameShare() async throws {
        let server = try LoopbackHTTPServer { req in
            if req.path.hasSuffix("links") { return .json(["results":[["disk_type":"quark","url":Self.sample,"state":"locked"]]]) }
            return .text(Self.searchRow,type:"application/json")
        }
        let e = try await VodPanSouEndpoint(server.start().absoluteString); defer { server.stop() }
        let c = VodPanSouClient(endpoint:e,gate:enabled,vault:PanFixtureVault(),writer:PanFixtureWriter())
        let old = try #require(try await c.search(title:"Fixture").results.first)
        let folder = try VodPanSouDestination(accountID:"u",folderID:"f",folderPath:"/")
        #expect(try await c.checkVisible([old]).first?.state == .locked)
        await #expect(throws: VodPanSouError.linkLocked) { try await c.prepareTransfer(old,to:folder) }
        server.setRoute { _ in .json(["code":0,"data":["total":1,"merged_by_type":["quark":[["url":Self.sample,"note":"Fixture","password":"corrected"]]]]]) }
        let corrected = try #require(try await c.search(title:"Fixture").results.first)
        #expect(corrected.id == old.id && corrected.share.extractionCode != old.share.extractionCode)
        _ = try await c.prepareTransfer(corrected,to:folder)
    }

    @Test func stale401AfterReloginDoesNotEraseNewTokenAndLogoutBlocksDelayedLogin() async throws {
        let transport = PanSuspendedTransport(), vault = PanFixtureVault(), e = try VodPanSouEndpoint("https://fixture.invalid")
        let c = VodPanSouClient(endpoint:e,gate:enabled,vault:vault,transport:transport)
        try vault.set(.init(bearer:"old.jwt",expiresAt:4_000_000_000),for:e)
        let request = Task { try await c.search(title:"slow") }; await transport.wait(for:1)
        let login = Task { try await c.login(username:"test",password:"synthetic") }; await transport.wait(for:2)
        await transport.release(1,200,#"{"token":"new.jwt","expires_at":4000000000}"#)
        try await login.value
        await transport.release(0,401,"{}")
        await #expect(throws: VodPanSouError.staleSession) { try await request.value }
        #expect(try vault.read(for:e)?.bearer == "new.jwt")
        let late = Task { try await c.login(username:"test",password:"synthetic") }; await transport.wait(for:3)
        try await c.logout()
        await transport.release(0,200,#"{"token":"later.jwt","expires_at":4000000000}"#)
        await #expect(throws: VodPanSouError.staleSession) { try await late.value }
        #expect(try vault.read(for:e) == nil)
    }

    @Test func inflightAndInputLimitsRejectWithoutOpeningMoreRequests() async throws {
        let t = PanSuspendedTransport(), e = try VodPanSouEndpoint("https://fixture.invalid")
        let c = VodPanSouClient(endpoint:e,gate:enabled,vault:PanFixtureVault(),transport:t)
        await #expect(throws: VodPanSouError.invalidInput) { try await c.search(title:" ") }
        await #expect(throws: VodPanSouError.invalidInput) { try await c.search(title:"x",limit:101) }
        let a = Task { try await c.health() }; await t.wait(for:1)
        let b = Task { try await c.health() }; await t.wait(for:2)
        let d = Task { try await c.health() }; await t.wait(for:3)
        await #expect(throws: VodPanSouError.rateLimited) { try await c.health() }
        await c.deactivate()
        for _ in 0..<3 { await t.release(0,200,#"{"status":"ok","auth_enabled":false}"#) }
        for task in [a,b,d] { await #expect(throws: VodPanSouError.staleSession) { try await task.value } }
    }
}
