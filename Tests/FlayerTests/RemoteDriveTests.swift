import Darwin
import Foundation
import Testing
@testable import Flayer

private let fakePassword = "fake-webdav-password-flayer-tests-0123456789"

private func multistatus(_ rows: [String], prefix: String = "D:", declare: String = "xmlns:D=\"DAV:\"") -> String {
    "<?xml version=\"1.0\" encoding=\"utf-8\"?><\(prefix)multistatus \(declare)>\(rows.joined())</\(prefix)multistatus>"
}

private func row(_ href: String, folder: Bool = false, size: Int? = nil, modified: String? = nil, prefix: String = "D:") -> String {
    let type = folder ? "<\(prefix)resourcetype><\(prefix)collection/></\(prefix)resourcetype>" : "<\(prefix)resourcetype/>"
    let length = size.map { "<\(prefix)getcontentlength>\($0)</\(prefix)getcontentlength>" } ?? ""
    let date = modified.map { "<\(prefix)getlastmodified>\($0)</\(prefix)getlastmodified>" } ?? ""
    return "<\(prefix)response><\(prefix)href>\(href)</\(prefix)href><\(prefix)propstat><\(prefix)prop>\(type)\(length)\(date)</\(prefix)prop>"
        + "<\(prefix)status>HTTP/1.1 200 OK</\(prefix)status></\(prefix)propstat></\(prefix)response>"
}

private func dav(_ body: String, status: Int = 207) -> LoopbackHTTPServer.Response {
    .text(body, status: status, type: "application/xml; charset=utf-8")
}

private func basic(_ user: String, _ password: String) -> String { "Basic " + Data("\(user):\(password)".utf8).base64EncodedString() }

private func tempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-remote-drive-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return url
}

/// Every suite that uses the scripted stub runs inside this one serialized suite: the stub is process-wide.
@Suite("Drive network stubs", .serialized) enum DriveStubSerial {}

/// Scripted answers for requests that must not reach the network. A response with a Location is delivered
/// as a redirect, the way a server's 302 reaches URLSession.
final class DriveStubProtocol: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status: Int = 200
        var location: String?
        var body = Data()
        /// The request fails with this URL error instead of answering.
        var failure: URLError.Code?
        /// After the headers the body never ends (a large file): the caller must cancel.
        var holdBody = false
    }
    nonisolated(unsafe) static var script: @Sendable (URLRequest) -> Answer = { _ in Answer(status: 500) }
    nonisolated(unsafe) static var seen: [URLRequest] = []
    nonisolated(unsafe) static var methods: [String] = []
    nonisolated(unsafe) static var stopped = 0
    private static let lock = NSLock()

    /// Replaces the script. `methods` keeps counting across installs, so a HEAD can never slip past a reset.
    static func install(_ script: @escaping @Sendable (URLRequest) -> Answer) {
        lock.lock(); self.script = script; seen = []; lock.unlock()
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return seen }
    static var allMethods: [String] { lock.lock(); defer { lock.unlock() }; return methods }
    static var stoppedCount: Int { lock.lock(); defer { lock.unlock() }; return stopped }
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DriveStubProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.lock(); Self.stopped += 1; Self.lock.unlock() }
    override func startLoading() {
        Self.lock.lock(); Self.seen.append(request); Self.methods.append(request.httpMethod ?? "GET"); let script = Self.script; Self.lock.unlock()
        let answer = script(request)
        let url = request.url!
        if let failure = answer.failure { client?.urlProtocol(self, didFailWithError: URLError(failure)); return }
        var headers: [String: String] = [:]
        if let location = answer.location { headers["Location"] = location }
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if let location = answer.location, let target = URL(string: location, relativeTo: url) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target.absoluteURL), redirectResponse: response)
            // The probe does not follow: the redirect response itself is the answer.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if answer.holdBody { client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 1024)); return }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension DriveStubSerial {
@Suite("WebDAV client", .serialized)
struct WebDAVClientTests {
    private func client(_ base: String = "https://dav.example.com/dav", directory: URL? = nil, timeout: TimeInterval = 5) -> WebDAVClient {
        WebDAVClient(baseURL: URL(string: base)!, authorization: { _ in basic("user01", fakePassword) },
                     configuration: { DriveStubProtocol.configuration }, timeout: timeout,
                     downloadDirectory: { directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("flayer-unused") })
    }

    @Test func multistatusParsesEveryPrefixStyle() throws {
        let cases: [(String, String)] = [
            (multistatus([row("/a/x.mkv", size: 5)]), "D:"),
            (multistatus([row("/a/x.mkv", size: 5, prefix: "d:")], prefix: "d:", declare: "xmlns:d=\"DAV:\""), "d:"),
            (multistatus([row("/a/x.mkv", size: 5, prefix: "")], prefix: "", declare: "xmlns=\"DAV:\""), ""),
            (multistatus([row("/a/x.mkv", size: 5, prefix: "ns0:")], prefix: "ns0:", declare: "xmlns:ns0=\"DAV:\""), "ns0:"),
        ]
        for (xml, label) in cases {
            let rows = try #require(WebDAVMultistatus.parse(Data(xml.utf8)), "prefix \(label)")
            #expect(rows.count == 1 && rows[0].href == "/a/x.mkv" && rows[0].size == 5 && !rows[0].isCollection, "prefix \(label)")
        }
        let folder = try #require(WebDAVMultistatus.parse(Data(multistatus([row("/a/", folder: true)]).utf8)))
        #expect(folder[0].isCollection)
        #expect(WebDAVMultistatus.parse(Data("not xml".utf8)) == nil)
        #expect(WebDAVMultistatus.parse(Data("<html><body/></html>".utf8)) == nil)
        let failed = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/a/y.mkv</D:href><D:propstat><D:prop><D:getcontentlength>9</D:getcontentlength></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response></D:multistatus>"
        #expect(try #require(WebDAVMultistatus.parse(Data(failed.utf8)))[0].size == nil)
    }

    @Test func datesParseWithAndWithoutFractionalSeconds() throws {
        let formats: [(String, Double)] = [
            ("Sun, 06 Nov 1994 08:49:37 GMT", 784111777), ("1994-11-06T08:49:37Z", 784111777),
            ("1994-11-06T08:49:37.250Z", 784111777.25), ("1994-11-06T08:49:37.250+00:00", 784111777.25),
        ]
        for (text, seconds) in formats {
            let rows = try #require(WebDAVMultistatus.parse(Data(multistatus([row("/a/z.mkv", modified: text)]).utf8)))
            let date = try #require(rows[0].modified, "\(text)")
            #expect(abs(date.timeIntervalSince1970 - seconds) < 0.001, "\(text)")
        }
    }

    @Test func listingResolvesHrefsFiltersAndSorts() async throws {
        let server = try LoopbackHTTPServer { _ in .notFound }
        let origin = try await server.start()
        defer { server.stop() }
        let port = origin.port ?? 0
        server.setRoute { _ in
            dav(multistatus([
                row("/dav/Movies/", folder: true),
                row("/dav/Movies/Ep%2010.mkv", size: 10),
                row("http://127.0.0.1:\(port)/dav/Movies/Ep%202.mkv", size: 2),
                row("/dav/Movies/Season%201/", folder: true),
                row("/dav/Movies/%E5%BD%B1%E7%89%87.mp4", size: 7),
                row("/dav/Movies/日本語.mkv", size: 8),
                row("/dav/Movies/sub.chs.srt", size: 1),
                row("/dav/Movies/notes.txt", size: 1),
                row("/dav/Movies/.hidden.mkv", size: 1),
                row("/dav/Movies/@eaDir/", folder: true),
                row("/dav/Movies/#recycle/", folder: true),
                row("/dav/Movies/list.m3u8", size: 1), row("/dav/Movies/disc.cue", size: 1), row("/dav/Movies/a.pls", size: 1),
                row("/dav/Movies/b.xspf", size: 1), row("/dav/Movies/c.asx", size: 1), row("/dav/Movies/d.wpl", size: 1), row("/dav/Movies/e.m3u", size: 1),
                row("http://evil.example/dav/Movies/Evil.mkv", size: 1),
                row("http://127.0.0.1:\(port + 1)/dav/Movies/OtherPort.mkv", size: 1),
                row("https://127.0.0.1:\(port)/dav/Movies/OtherScheme.mkv", size: 1),
                row("/other/Outside.mkv", size: 1),
                row("/dav/Movies/../../etc/Escape.mkv", size: 1),
                row("/dav/Movies/a%2Fb.mkv", size: 1), row("/dav/Movies/a%5Cb.mkv", size: 1), row("/dav/Movies/%2e%2e/x.mkv", size: 1),
                row("/dav/Movies/q.mkv?token=x", size: 1),
            ]))
        }
        let base = origin.appendingPathComponent("dav")
        let client = WebDAVClient(baseURL: base, authorization: { _ in basic("user01", fakePassword) })
        let entries = try await client.list(origin.appendingPathComponent("dav/Movies"))
        #expect(Set(entries.map(\.name)) == ["Season 1", "Ep 2.mkv", "Ep 10.mkv", "sub.chs.srt", "影片.mp4", "日本語.mkv"])
        #expect(entries.map(\.name) == NetworkShareBrowser.sorted(entries).map(\.name) && entries[0].name == "Season 1")
        let names = entries.map(\.name)
        #expect(try #require(names.firstIndex(of: "Ep 2.mkv")) < #require(names.firstIndex(of: "Ep 10.mkv")))
        let kinds = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.kind) })
        #expect(kinds["Season 1"] == .folder && kinds["sub.chs.srt"] == .subtitle && kinds["影片.mp4"] == .media && kinds["日本語.mkv"] == .media)
        #expect(entries[0].url.absoluteString.hasSuffix("/dav/Movies/Season%201/"))
        #expect(entries.first { $0.name == "Ep 2.mkv" }?.size == 2 && entries.first { $0.name == "Ep 10.mkv" }?.size == 10)
        let request = try #require(server.requests.first)
        #expect(request.method == "PROPFIND" && request.header("depth") == "1")
        #expect(request.header("authorization") == basic("user01", fakePassword))
        #expect(request.path == "/dav/Movies/")
    }

    @Test func aListingWhoseRowsAreAllOutsideTheFolderIsAnErrorButAnEmptyFolderIsNot() async throws {
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([row("https://evil.example/dav/a.mkv"), row("/other/b.mkv")]).utf8)) }
        let folder = URL(string: "https://dav.example.com/dav/")!
        await #expect(throws: FlayerError.self) { _ = try await client().list(folder) }
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([row("/dav/", folder: true)]).utf8)) }
        #expect(try await client().list(folder).isEmpty)
    }

    @Test func aHugeListingIsRefused() async throws {
        let rows = (0...WebDAVClient.entryLimit).map { row("/dav/f\($0).mkv", size: 1) }
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus(rows).utf8)) }
        do { _ = try await client().list(URL(string: "https://dav.example.com/dav/")!); Issue.record("the cap must apply") }
        catch let error as FlayerError { #expect(error.category == .network) }
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus(Array(rows.prefix(WebDAVClient.entryLimit))).utf8)) }
        #expect(try await client().list(URL(string: "https://dav.example.com/dav/")!).count == WebDAVClient.entryLimit)
    }

    @Test func aFolderOutsideTheBasePathIsNeverRequested() async throws {
        DriveStubProtocol.install { _ in .init(status: 207, body: Data(multistatus([]).utf8)) }
        let c = client()
        for target in ["https://dav.example.com/other", "https://evil.example/dav", "http://dav.example.com/dav", "https://dav.example.com/dav/%2e%2e/other",
                       "https://dav.example.com/dav/a%2Fb", "https://dav.example.com/dav/a%5cb"] {
            await #expect(throws: FlayerError.self, "\(target)") { _ = try await c.list(URL(string: target)!) }
        }
        #expect(DriveStubProtocol.requests.isEmpty)
    }

    @Test func statusAndTransportErrorsMapToFlayerErrorsWithoutCredentials() async throws {
        let secret = basic("user01", fakePassword)
        let table: [(DriveStubProtocol.Answer, FlayerError.Category)] = [
            (.init(status: 401), .permissionDenied), (.init(status: 403), .permissionDenied), (.init(status: 404), .fileNotFound),
            (.init(status: 500), .network), (.init(status: 200, body: Data("hello".utf8)), .network), (.init(status: 207, body: Data("<html/>".utf8)), .network),
            (.init(failure: .cannotConnectToHost), .network), (.init(failure: .networkConnectionLost), .network), (.init(failure: .timedOut), .timeout),
        ]
        for (answer, category) in table {
            DriveStubProtocol.install { _ in answer }
            do { _ = try await client().list(URL(string: "https://dav.example.com/dav/")!); Issue.record("expected failure \(answer.status)/\(String(describing: answer.failure))") }
            catch let error as FlayerError {
                #expect(error.category == category, "status \(answer.status) failure \(String(describing: answer.failure))")
                if category == .network || category == .timeout { #expect(error.recoveries == [.retry]) }
                let text = error.message + (error.detail ?? "")
                #expect(!text.contains(fakePassword) && !text.contains(secret) && !text.contains("user01"))
            }
        }
    }

    @Test func aRedirectToAnotherOriginIsNotFollowed() async throws {
        DriveStubProtocol.install { request in
            request.url?.host == "dav.example.com" ? .init(status: 307, location: "https://other.example.net/dav/") : .init(status: 207, body: Data(multistatus([]).utf8))
        }
        do { _ = try await client().list(URL(string: "https://dav.example.com/dav/")!); Issue.record("the redirect must fail") }
        catch let error as FlayerError { #expect(error.category == .network) }
        #expect(DriveStubProtocol.requests.allSatisfy { $0.url?.host == "dav.example.com" })
    }

    @Test func subtitleDownloadsAreCappedAndKeptInTheGivenFolder() async throws {
        let body = Data(repeating: 0x41, count: 4096)
        let server = try LoopbackHTTPServer { request in request.path.hasSuffix("missing.srt") ? .notFound : .init(status: 200, body: body) }
        let origin = try await server.start()
        let directory = try tempDirectory()
        defer { server.stop(); try? FileManager.default.removeItem(at: directory) }
        let client = WebDAVClient(baseURL: origin, authorization: { _ in basic("user01", fakePassword) }, downloadDirectory: { directory })
        let saved = try await client.download(origin.appendingPathComponent("a/Ep 1.chs.srt"))
        #expect(saved.path.hasPrefix(directory.path) && saved.lastPathComponent == "Ep 1.chs.srt")
        #expect(try Data(contentsOf: saved) == body)
        #expect(server.requests.contains { $0.method == "GET" && $0.header("authorization") == basic("user01", fakePassword) })
        await #expect(throws: FlayerError.self) { _ = try await client.download(origin.appendingPathComponent("a/big.srt"), maxBytes: 100) }
        await #expect(throws: FlayerError.self) { _ = try await client.download(origin.appendingPathComponent("a/missing.srt")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }

    @Test func fileNamesAreLimitedByUtf8BytesAndKeepTheirExtension() {
        #expect(WebDAVClient.safeFileName("../x:y\u{1}.srt") == ".._x_y_.srt" && WebDAVClient.safeFileName("..") == "subtitle.srt" && WebDAVClient.safeFileName("") == "subtitle.srt")
        let long = String(repeating: "字", count: 300) + ".chs.srt"
        let name = WebDAVClient.safeFileName(long)
        #expect(name.utf8.count <= 200 && name.hasSuffix(".srt") && name.hasPrefix("字"))
        #expect(WebDAVClient.safeFileName(String(repeating: "a", count: 300) + ".srt").utf8.count <= 200)
        #expect(WebDAVClient.safeFileName("ok.srt") == "ok.srt")
    }

    @Test func encodedSeparatorsAndDotSegmentsAreNeverInside() {
        let base = URL(string: "https://dav.example.com/dav")!
        for good in ["https://dav.example.com/dav", "https://dav.example.com/dav/a/b.mkv", "https://dav.example.com/dav/%E5%BD%B1.mkv", "https://DAV.example.com:443/dav/x"] {
            #expect(WebDAVClient.isInside(URL(string: good)!, base: base), "\(good)")
        }
        for bad in ["https://dav.example.com/dav/a%2Fb.mkv", "https://dav.example.com/dav/a%2fb.mkv", "https://dav.example.com/dav/a%5Cb.mkv", "https://dav.example.com/dav/a%5cb.mkv",
                    "https://dav.example.com/dav/%2E%2E/x", "https://dav.example.com/dav/%2e%2e/x", "https://dav.example.com/dav/%2e/x", "https://dav.example.com/dav/../x",
                    "https://dav.example.com/davx/a", "https://dav.example.com/", "http://dav.example.com/dav/a", "https://dav.example.com:8443/dav/a"] {
            #expect(!WebDAVClient.isInside(URL(string: bad)!, base: base), "\(bad)")
        }
    }

    @Test func theConfiguredProxyIsAppliedExceptForLoopback() {
        let configuration = URLSessionConfiguration.ephemeral
        WebDAVClient.applyProxy(URL(string: "http://proxy.example.com:3128"), to: configuration)
        let dictionary = configuration.connectionProxyDictionary as? [String: Any]
        #expect(dictionary?["HTTPProxy"] as? String == "proxy.example.com" && dictionary?["HTTPSPort"] as? Int == 3128)
        #expect((dictionary?["ExceptionsList"] as? [String])?.contains("127.0.0.1") == true)
        let socks = URLSessionConfiguration.ephemeral
        WebDAVClient.applyProxy(URL(string: "socks5://127.0.0.1:1080"), to: socks)
        #expect((socks.connectionProxyDictionary as? [String: Any])?["SOCKSPort"] as? Int == 1080)
        let none = URLSessionConfiguration.ephemeral
        WebDAVClient.applyProxy(nil, to: none)
        #expect(none.connectionProxyDictionary == nil)
    }
}
}

/// Mutable facts about a pretend QuarkFS installation, with real (temporary) files for the records.
private final class QuarkWorld: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var _installed = true, _running = true, _pid: Int32 = 4242, _path = "/Applications/QuarkFS.app/Contents/MacOS/QuarkFSEngine"
    private var _start: (UInt64, UInt64) = (100, 200), _zombie = false, _alive = true
    private var _launches = 0
    static let bundle = "/Applications/QuarkFS.app"
    let password = String(repeating: "qZ9_-", count: 8)

    init() throws { directory = try tempDirectory() }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func set(installed: Bool? = nil, running: Bool? = nil, pid: Int32? = nil, path: String? = nil, start: (UInt64, UInt64)? = nil, zombie: Bool? = nil, alive: Bool? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let installed { _installed = installed }; if let running { _running = running }; if let pid { _pid = pid }
        if let path { _path = path }; if let start { _start = start }; if let zombie { _zombie = zombie }; if let alive { _alive = alive }
    }
    var launches: Int { lock.lock(); defer { lock.unlock() }; return _launches }
    func launched() { lock.lock(); _launches += 1; lock.unlock() }

    var credentialsURL: URL { directory.appendingPathComponent("WebDAV-Credentials.json") }
    var recordURL: URL { directory.appendingPathComponent("Runtime/WebDAV-engine.json") }

    func writeCredentials(_ object: [String: Any]? = nil, mode: mode_t = 0o600) throws {
        try JSONSerialization.data(withJSONObject: object ?? ["username": "quarkuser", "password": password]).write(to: credentialsURL)
        chmod(credentialsURL.path, mode)
    }
    func writeRecord(mode: mode_t = 0o600, pid: Int32? = nil, start: (UInt64, UInt64) = (100, 200)) throws {
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["pid": Int(pid ?? 4242), "startSeconds": start.0, "startMicroseconds": start.1]).write(to: recordURL)
        chmod(recordURL.path, mode)
    }
    func removeRecord() { try? FileManager.default.removeItem(at: recordURL) }

    var bridge: QuarkFSBridge {
        QuarkFSBridge(credentialsURL: credentialsURL, settingsDomain: "flayer.tests.quarkfs.unused",
                      installedApplication: { [self] in lock.lock(); defer { lock.unlock() }; return _installed ? URL(fileURLWithPath: Self.bundle) : nil },
                      applicationRunning: { [self] in lock.lock(); defer { lock.unlock() }; return _running },
                      processFacts: { [self] pid in
                          lock.lock(); defer { lock.unlock() }
                          guard _alive, pid == _pid else { return nil }
                          return .init(startSeconds: _start.0, startMicroseconds: _start.1, path: _path, isZombie: _zombie)
                      })
    }
}

@Suite("QuarkFS bridge", .serialized)
struct QuarkFSBridgeTests {
    private let long = String(repeating: "aB3_-", count: 8)

    @Test func theCredentialFileIsAcceptedOnlyWhenItIsPrivateAndPlain() throws {
        let world = try QuarkWorld()
        let target = world.bridge
        #expect(target.credentialFile() == nil)
        try world.writeCredentials(["username": "quark_user-1", "password": long])
        let good = try #require(target.credentialFile())
        #expect(good.username == "quark_user-1" && good.password == long)
        #expect(!"\(good)".contains(long) && !String(reflecting: good).contains(long))
        for mode: mode_t in [0o640, 0o604, 0o660, 0o644, 0o666, 0o620, 0o602] {
            try world.writeCredentials(["username": "u", "password": long], mode: mode)
            #expect(target.credentialFile() == nil, "mode \(String(mode, radix: 8))")
        }
        let bad: [[String: Any]] = [
            ["username": "", "password": long], ["username": "bad name", "password": long], ["username": "ü", "password": long],
            ["username": "u", "password": String(long.prefix(31))], ["username": "u", "password": long + "!"], ["username": "u"], ["password": long],
            ["username": 5, "password": long], ["username": String(repeating: "a", count: 129), "password": long],
            ["username": "u", "password": String(repeating: "a", count: 257)],
        ]
        for object in bad { try world.writeCredentials(object); #expect(target.credentialFile() == nil, "\(object.keys)") }
        try world.writeCredentials(["username": String(repeating: "a", count: 128), "password": String(repeating: "b", count: 256)])
        #expect(target.credentialFile() != nil)
        try world.writeCredentials(["username": "u", "password": String(repeating: "b", count: 32)])
        #expect(target.credentialFile() != nil)

        // Size: over 4096 bytes is refused even when the JSON is valid.
        let padded = "{\"username\":\"u\",\"password\":\"\(long)\"}" + String(repeating: " ", count: 4100)
        try Data(padded.utf8).write(to: world.credentialsURL); chmod(world.credentialsURL.path, 0o600)
        #expect(target.credentialFile() == nil)
        try Data().write(to: world.credentialsURL); chmod(world.credentialsURL.path, 0o600)
        #expect(target.credentialFile() == nil)

        let real = world.directory.appendingPathComponent("real.json")
        try JSONSerialization.data(withJSONObject: ["username": "u", "password": long]).write(to: real)
        chmod(real.path, 0o600)
        try FileManager.default.removeItem(at: world.credentialsURL)
        try FileManager.default.createSymbolicLink(at: world.credentialsURL, withDestinationURL: real)
        #expect(target.credentialFile() == nil)
        try FileManager.default.removeItem(at: world.credentialsURL)
        try FileManager.default.createDirectory(at: world.credentialsURL, withIntermediateDirectories: false)
        #expect(target.credentialFile() == nil)
    }

    @Test func credentialsAreHandedOutOnlyToTheRealEngine() throws {
        let world = try QuarkWorld()
        try world.writeCredentials()
        try world.writeRecord()
        #expect(world.bridge.credentials() != nil && world.bridge.isRunning)
        // The app is not running.
        world.set(running: false); #expect(world.bridge.credentials() == nil && !world.bridge.isRunning); world.set(running: true)
        // The recorded process is gone, reused (another start time), a zombie, or lives outside the bundle.
        world.set(alive: false); #expect(world.bridge.credentials() == nil); world.set(alive: true)
        world.set(start: (101, 200)); #expect(world.bridge.credentials() == nil); world.set(start: (100, 201)); #expect(world.bridge.credentials() == nil)
        world.set(start: (100, 200), zombie: true); #expect(world.bridge.credentials() == nil); world.set(zombie: false)
        for path in ["/usr/local/bin/rclone", "/Applications/QuarkFS.app.evil/Contents/MacOS/x", "/Applications/QuarkFSX.app/Contents/MacOS/x", "/Applications/QuarkFS.app"] {
            world.set(path: path); #expect(world.bridge.credentials() == nil, "\(path)")
        }
        world.set(path: "/Applications/QuarkFS.app/Contents/Resources/bin/rclone"); #expect(world.bridge.credentials() != nil)
        // Another process at the recorded pid.
        try world.writeRecord(pid: 99); #expect(world.bridge.credentials() == nil)
        // The record itself must be a private regular file.
        try world.writeRecord(mode: 0o660); #expect(world.bridge.credentials() == nil)
        try world.writeRecord(mode: 0o644); #expect(world.bridge.credentials() == nil)
        try world.writeRecord(); #expect(world.bridge.credentials() != nil)
        let link = world.directory.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: world.recordURL, to: link)
        try FileManager.default.createSymbolicLink(at: world.recordURL, withDestinationURL: link)
        #expect(world.bridge.credentials() == nil)
        world.removeRecord(); #expect(world.bridge.credentials() == nil)
        try Data("garbage".utf8).write(to: world.recordURL); chmod(world.recordURL.path, 0o600)
        #expect(world.bridge.credentials() == nil)
        // Without credentials nothing is authorized either, whatever the engine is.
        try world.writeRecord(); try FileManager.default.removeItem(at: world.credentialsURL)
        #expect(world.bridge.credentials() == nil)
    }

    @Test func thePortComesFromTheSettingsAndFallsBackTo8686() throws {
        let world = try QuarkWorld()
        let domain = "flayer.tests.quarkfs." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let target = QuarkFSBridge(credentialsURL: world.credentialsURL, settingsDomain: domain, installedApplication: { nil })
        #expect(target.port == 8686 && target.baseURL.absoluteString == "http://127.0.0.1:8686/")
        let cases: [(Any, Int)] = [(Data(#"{"infusePort": 9001}"#.utf8), 9001), (Data(#"{"infusePort": 1024}"#.utf8), 1024),
                                   (Data(#"{"infusePort": 65535}"#.utf8), 65535), (Data(#"{"infusePort": 1023}"#.utf8), 8686),
                                   (Data(#"{"infusePort": 65536}"#.utf8), 8686), (Data(#"{"infusePort": "9001"}"#.utf8), 8686),
                                   (Data(#"{"infusePort": 90.5}"#.utf8), 8686), (Data(#"{"infusePort": true}"#.utf8), 8686),
                                   (Data(#"{"other": 1}"#.utf8), 8686), (Data("garbage".utf8), 8686), (#"{"infusePort": 7777}"#, 7777)]
        for (value, expected) in cases {
            defaults.set(value, forKey: QuarkFSBridge.settingsKey)
            target.refresh()
            #expect(target.port == expected, "\(value)")
        }
        #expect(target.baseURL.absoluteString == "http://127.0.0.1:7777/")
    }

    @Test func statusDistinguishesMissingAppOldAppStoppedAndReady() throws {
        let world = try QuarkWorld()
        world.set(installed: false); #expect(world.bridge.status() == .notInstalled && world.bridge.provider().availability == .hidden)
        world.set(installed: true); #expect(world.bridge.status() == .needsUpgrade)
        try world.writeCredentials(); try world.writeRecord()
        #expect(world.bridge.status() == .available(URL(string: "http://127.0.0.1:8686/")!))
        world.set(running: false); #expect(world.bridge.status() == .notRunning)
        #expect(world.bridge.provider().availability == .ready)
        world.set(installed: false); #expect(world.bridge.status() == .notInstalled)
    }

    @Test func theProviderMapsFailuresToQuarkStates() throws {
        let world = try QuarkWorld()
        let provider = world.bridge.provider()
        let open = QuarkFSBridge.bundleID
        #expect(provider.issue(for: QuarkFSBridge.notRunningError()) == RemoteDriveIssue(message: "QuarkFS 没有运行", openApplicationBundleID: open))
        #expect(provider.issue(for: FlayerError(category: .network, message: "x"))?.openApplicationBundleID == open)
        #expect(provider.issue(for: QuarkFSBridge.needsUpgradeError())?.message.contains("1.1.3") == true)
        #expect(provider.issue(for: QuarkFSBridge.notInstalledError())?.openApplicationBundleID == nil)
        #expect(provider.issue(for: FlayerError(category: .permissionDenied, message: "x"))?.message.contains("重启") == true)
        #expect(provider.issue(for: FlayerError(category: .fileNotFound, message: "x")) == nil)
        #expect(provider.footnote?.contains("23018") == true)
    }
}

extension DriveStubSerial {
@Suite("QuarkFS background start", .serialized)
struct QuarkFSStarterTests {
    private func starter(_ world: QuarkWorld, becomesReady: Bool = true, timeout: TimeInterval = 2, delay: TimeInterval = 0) -> QuarkFSStarter {
        QuarkFSStarter(bridge: world.bridge, launch: {
            world.launched()
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            if becomesReady { try? world.writeRecord(); world.set(running: true) }
        }, timeout: timeout, interval: 0.02)
    }

    private func stopped() throws -> QuarkWorld {
        let world = try QuarkWorld()
        try world.writeCredentials(); try world.writeRecord(); world.set(running: false)
        return world
    }

    @Test func launchesThenWaitsUntilTheEngineAnswers() async throws {
        let world = try stopped()
        let probes = Counter()
        try await starter(world).ensureReady { if probes.next() < 3 { throw FlayerError(category: .network, message: "x") } }
        #expect(world.launches == 1 && probes.count == 3 && world.bridge.isRunning)
    }

    @Test func timesOutWithTheNotRunningError() async throws {
        let world = try stopped()
        do { try await starter(world, becomesReady: false, timeout: 0.3).ensureReady { }; Issue.record("must time out") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.notRunning" && error.category == .network) }
        #expect(world.launches == 1)
        // A running engine that refuses the credentials ends with the permission error.
        let refused = try stopped()
        do { try await starter(refused, timeout: 0.3).ensureReady { throw FlayerError(category: .permissionDenied, message: "x") }; Issue.record("must fail") }
        catch let error as FlayerError { #expect(error.category == .permissionDenied) }
    }

    @Test func doesNotLaunchWhenAlreadyRunningOrNotInstalled() async throws {
        let running = try QuarkWorld()
        try running.writeCredentials(); try running.writeRecord()
        try await starter(running).ensureReady { Issue.record("no probe is needed") }
        #expect(running.launches == 0)
        let missing = try QuarkWorld()
        missing.set(installed: false)
        do { try await starter(missing).ensureReady { }; Issue.record("not installed") }
        catch let error as FlayerError { #expect(error.detail == "quarkfs.notInstalled") }
        #expect(missing.launches == 0)
    }

    @Test func aMissingCredentialFileLaunchesOnceAndThenShowsTheUpgradeMessage() async throws {
        let world = try QuarkWorld()
        world.set(running: false)
        let once = starter(world, becomesReady: false, timeout: 0.2)
        for attempt in 1...3 {
            do { try await once.ensureReady { }; Issue.record("needs an upgrade") }
            catch let error as FlayerError { #expect(error.detail == "quarkfs.needsUpgrade", "attempt \(attempt)") }
        }
        #expect(world.launches == 1)
    }

    @Test func aFirstRunThatCreatesTheCredentialFileSucceeds() async throws {
        let world = try QuarkWorld()
        world.set(running: false)
        let starter = QuarkFSStarter(bridge: world.bridge, launch: {
            world.launched(); try? world.writeCredentials(); try? world.writeRecord(); world.set(running: true)
        }, timeout: 2, interval: 0.02)
        try await starter.ensureReady { }
        #expect(world.launches == 1)
    }

    @Test func concurrentRequestsShareOneLaunch() async throws {
        let world = try stopped()
        let shared = starter(world, delay: 0.15)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 { group.addTask { try await shared.ensureReady { } } }
            try await group.waitForAll()
        }
        #expect(world.launches == 1)
    }

    @Test func cancellingTheWaitStopsIt() async throws {
        let world = try stopped()
        let shared = starter(world, becomesReady: false, timeout: 30)
        let started = Date()
        let waiting = Task { try await shared.ensureReady { } }
        try await Task.sleep(nanoseconds: 150_000_000)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(Date().timeIntervalSince(started) < 5)
        // The next request starts a new wait (and a new launch), since nobody was left waiting.
        let again = Task { try await shared.ensureReady { } }
        try await Task.sleep(nanoseconds: 100_000_000)
        again.cancel()
        _ = try? await again.value
        #expect(world.launches == 2)
    }

    @Test func theProviderStartsQuarkBeforeListingAndResolving() async throws {
        let world = try stopped()
        let base = world.bridge.baseURL
        DriveStubProtocol.install { request in
            guard request.value(forHTTPHeaderField: "Authorization") != nil else { return .init(status: 401) }
            return request.httpMethod == "PROPFIND" ? .init(status: 207, body: Data(multistatus([row("/", folder: true), row("/a.mkv", size: 1)]).utf8)) : .init(status: 206)
        }
        let shared = starter(world)
        let provider = WebDAVDriveProvider(
            id: "quarkfs", displayName: "Q", baseURL: { base },
            credentials: { world.bridge.credentials().map { .init(username: $0.username, password: $0.password) } },
            preparingNote: { world.bridge.isRunning ? nil : "正在启动 QuarkFS…" },
            prepare: { probe in try await shared.ensureReady(probe: probe) },
            configuration: { DriveStubProtocol.configuration })
        #expect(provider.preparingNote == "正在启动 QuarkFS…")
        let entries = try await provider.list(provider.rootFolder)
        #expect(entries.map(\.name) == ["a.mkv"] && world.launches == 1 && provider.preparingNote == nil)
        world.set(running: false)
        let resolved = try await provider.resolve(MediaSource(url: base.appendingPathComponent("a.mkv"), kind: .url))
        #expect(world.launches == 2 && resolved.headers["Authorization"] == basic("quarkuser", world.password))
    }
}
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock(); private var value = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value.addTimeInterval(seconds); lock.unlock() }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

extension DriveStubSerial {
@Suite("WebDAV servers and the drive registry", .serialized)
struct WebDAVServerTests {
    @Test func addressValidationTable() throws {
        let good: [(String, String)] = [
            ("https://dav.example.com/dav/", "https://dav.example.com/dav"), ("https://dav.pikpak.ai/", "https://dav.pikpak.ai/"),
            ("https://dav.example.com", "https://dav.example.com/"), ("http://127.0.0.1:8686/", "http://127.0.0.1:8686/"),
            ("http://localhost:5244/dav", "http://localhost:5244/dav"), ("http://[::1]:8080/", "http://[::1]:8080/"),
            ("http://192.168.1.20:5244/dav", "http://192.168.1.20:5244/dav"), ("http://10.0.0.5/", "http://10.0.0.5/"),
            ("http://172.16.0.1/", "http://172.16.0.1/"), ("http://172.31.255.1/", "http://172.31.255.1/"),
            ("http://169.254.10.10/", "http://169.254.10.10/"), ("http://nas.local:5244/", "http://nas.local:5244/"),
            ("nas.local:5244/dav", "http://nas.local:5244/dav"), ("192.168.1.2:5244", "http://192.168.1.2:5244/"),
            ("dav.example.com/dav", "https://dav.example.com/dav"), ("https://dav.example.com/我的/", "https://dav.example.com/%E6%88%91%E7%9A%84"),
            ("https://010.1.1.1/", "https://010.1.1.1/"),
        ]
        for (input, expected) in good { #expect(try FlayerWebDAVServer.validatedBaseURL(input).absoluteString == expected, "\(input)") }
        let bad = ["http://dav.example.com/", "http://8.8.8.8/", "http://172.32.0.1/", "http://172.15.0.1/", "http://192.169.0.1/",
                   "http://11.0.0.1/", "http://169.253.0.1/", "http://example.local.evil.com/", "https://user:pw@dav.example.com/",
                   "https://user@dav.example.com/", "https://dav.example.com/?a=1", "https://dav.example.com/#x", "ftp://dav.example.com/",
                   "", "https://", "https://dav.example.com:99999/",
                   // Numeric forms other than canonical dotted-quad never get the http exception.
                   "http://010.1.1.1/", "http://0172.16.0.1/", "http://172.016.0.1/", "http://0x7f.0.0.1/", "http://0x0a.1.1.1/", "http://127.1/",
                   "http://2130706433/", "http://192.168.1/", "http://192.168.001.1/", "http://10.0.0.256/", "http://1.2.3.4.5/", "http://127.0.0.1.evil.com/"]
        for input in bad { #expect(throws: FlayerError.self, "\(input)") { _ = try FlayerWebDAVServer.validatedBaseURL(input) } }
    }

    @Test func pikPakPresetIsHttpsAndEditable() throws {
        let draft = NASBrowserState.pikPakDraft
        #expect(draft.name == "PikPak" && draft.address == "https://dav.pikpak.ai/" && draft.isPikPak)
        let url = try FlayerWebDAVServer.validatedBaseURL(draft.address)
        #expect(url.scheme == "https" && url.host == "dav.pikpak.ai")
        #expect(FlayerWebDAVServer(name: "PikPak", baseURL: url, userName: "u").isPikPak)
        #expect(FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: "https://dav.mypikpak.com/")!, userName: "u").isPikPak)
        #expect(!FlayerWebDAVServer(name: "x", baseURL: URL(string: "https://dav.example.com/")!, userName: "u").isPikPak)
        #expect(throws: FlayerError.self) { _ = try FlayerWebDAVServer.validatedBaseURL("http://dav.pikpak.ai/") }
    }

    private struct World {
        let registry: RemoteDriveRegistry
        let store: MemoryMediaServerTokenStore
        let servers: [FlayerWebDAVServer]
        let quark: QuarkWorld
    }

    private func world() throws -> World {
        let quark = try QuarkWorld()
        try quark.writeCredentials(); try quark.writeRecord()
        let pikPak = FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: "https://dav.pikpak.ai/")!, userName: "pikuser")
        let alist = FlayerWebDAVServer(name: "AList", baseURL: URL(string: "https://alist.example.com:5244/dav")!, userName: "alice")
        let nested = FlayerWebDAVServer(name: "Nested", baseURL: URL(string: "https://alist.example.com:5244/dav/team")!, userName: "bob")
        let open = FlayerWebDAVServer(name: "Open", baseURL: URL(string: "http://192.168.1.9:5244/")!, userName: "")
        let store = MemoryMediaServerTokenStore([pikPak.keychainAccount: "pik-secret", alist.keychainAccount: fakePassword, nested.keychainAccount: "bob-secret"])
        let servers = [pikPak, alist, nested, open]
        let registry = RemoteDriveRegistry()
        registry.setProviders([quark.bridge.provider()], for: .quarkFS)
        registry.setProviders(WebDAVDriveProvider.providers(servers: servers, passwords: store), for: .webDAV)
        return World(registry: registry, store: store, servers: servers, quark: quark)
    }

    @Test func eachProviderOwnsAndAuthorizesOnlyItsOwnOriginAndBasePath() throws {
        let w = try world()
        let drives = w.registry.providers.compactMap { $0 as? WebDAVDriveProvider }
        #expect(drives.count == 5)
        func header(_ text: String) -> [String?] {
            let url = URL(string: text)!
            return drives.filter { $0.owns(url) }.map { $0.authorization(for: url) }
        }
        let quarkHeader = basic("quarkuser", w.quark.password)
        #expect(header("http://127.0.0.1:8686/a/b.mkv") == [quarkHeader])
        #expect(header("https://dav.pikpak.ai/My%20Pack/a.mkv") == [basic("pikuser", "pik-secret")])
        #expect(header("https://alist.example.com:5244/dav/Movies/a.mkv") == [basic("alice", fakePassword)])
        #expect(header("http://192.168.1.9:5244/a.mkv") == [nil])
        let none = [
            "http://127.0.0.1:8687/a.mkv", "https://127.0.0.1:8686/a.mkv", "http://localhost:8686/a.mkv", "http://127.0.0.2:8686/a.mkv",
            "http://dav.pikpak.ai/a.mkv", "https://dav.pikpak.ai:8443/a.mkv", "https://dav.pikpak.ai.evil.com/a.mkv", "https://pikpak.ai/a.mkv",
            "https://alist.example.com:5244/other/a.mkv", "https://alist.example.com:5244/davx/a.mkv", "https://alist.example.com/dav/a.mkv",
            "https://alist.example.com:5244/dav/../secret/a.mkv", "https://alist.example.com:5244/dav/a%2Fb.mkv", "http://192.168.1.9:5245/a.mkv",
            "https://example.org/a.mkv", "https://dl-1.mypikpak.net/a.mkv?sign=x",
        ]
        for text in none { #expect(header(text).isEmpty, "\(text)"); #expect(!w.registry.owns(URL(string: text)!), "\(text)") }
        #expect(!w.registry.owns(URL(fileURLWithPath: "/tmp/a.mkv")))
    }

    @Test func theMostSpecificOwnerWinsAndGroupsAreReplacedIndependently() async throws {
        let w = try world()
        let team = URL(string: "https://alist.example.com:5244/dav/team/x.mkv")!
        let outer = URL(string: "https://alist.example.com:5244/dav/other/x.mkv")!
        #expect(w.registry.owner(of: team)?.displayName == "Nested" && w.registry.owner(of: outer)?.displayName == "AList")
        // The header of the deepest server is the one a resolve produces, whatever the order of registration.
        DriveStubProtocol.install { _ in .init(status: 206) }
        let stubbed = RemoteDriveRegistry()
        let inner = FlayerWebDAVServer(name: "Inner", baseURL: URL(string: "https://dav.example.com/a/b")!, userName: "inner")
        let outerServer = FlayerWebDAVServer(name: "Outer", baseURL: URL(string: "https://dav.example.com/a")!, userName: "outer")
        let passwords = MemoryMediaServerTokenStore([inner.keychainAccount: "i", outerServer.keychainAccount: "o"])
        for order in [[inner, outerServer], [outerServer, inner]] {
            stubbed.setProviders(WebDAVDriveProvider.providers(servers: order, passwords: passwords, configuration: { DriveStubProtocol.configuration }), for: .webDAV)
            let resolved = try await stubbed.resolve(MediaSource(url: URL(string: "https://dav.example.com/a/b/f.mkv")!, kind: .url))
            #expect(resolved.headers["Authorization"] == basic("inner", "i"))
        }
        // Replacing one group never drops another module's providers.
        let before = w.registry.providers.count
        w.registry.setProviders([], for: .webDAV)
        #expect(w.registry.provider(id: "quarkfs") != nil && w.registry.providers.count == before - 4)
        let other = RemoteDriveGroup("tests.other")
        w.registry.setProviders(WebDAVDriveProvider.providers(servers: [inner], passwords: passwords), for: other)
        w.registry.setProviders(WebDAVDriveProvider.providers(servers: [outerServer], passwords: passwords), for: .webDAV)
        #expect(w.registry.providers.count == 3 && w.registry.owns(URL(string: "https://dav.example.com/a/b/f.mkv")!))
        w.registry.removeProviders(for: other)
        #expect(w.registry.providers.count == 2 && w.registry.provider(id: "quarkfs") != nil)
    }

    @Test func anAnonymousServerAndAMissingPasswordGetNoHeader() throws {
        let w = try world()
        let drives = w.registry.providers.compactMap { $0 as? WebDAVDriveProvider }
        #expect(drives[4].authorization(for: URL(string: "http://192.168.1.9:5244/a.mkv")!) == nil)
        let alist = URL(string: "https://alist.example.com:5244/dav/a.mkv")!
        #expect(drives[2].authorization(for: alist) != nil)
        try w.store.setToken(nil, for: w.servers[1].keychainAccount)
        #expect(drives[2].authorization(for: alist) == nil)
    }

    @Test func serversStayOutOfPreferencesWithoutTheirPasswords() throws {
        let w = try world()
        var prefs = FlayerPreferences()
        #expect(prefs.webDAVServers.isEmpty)
        prefs.webDAVServers = w.servers
        let data = try JSONEncoder().encode(prefs)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains(fakePassword) && !text.contains("pik-secret") && !text.lowercased().contains("password"))
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: data) == prefs)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "webDAVServers")
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object)).webDAVServers.isEmpty)
        object["webDAVServers"] = "damaged"
        #expect(try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object)).webDAVServers.isEmpty)
    }

    @Test func oneBadEntryNeverEmptiesTheListAndInvalidOnesAreDropped() throws {
        let valid = FlayerWebDAVServer(name: "A", baseURL: URL(string: "https://dav.example.com/dav")!, userName: "u")
        let encoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        func entry(_ change: (inout [String: Any]) -> Void) -> [String: Any] { var copy = encoded; change(&copy); return copy }
        let entries: [Any] = [
            encoded,
            entry { $0["id"] = UUID().uuidString; $0["baseURL"] = "http://dav.example.com/" },        // plain http on the internet
            entry { $0["id"] = UUID().uuidString; $0["baseURL"] = "https://u:p@dav.example.com/x" },  // user info
            entry { $0["id"] = UUID().uuidString; $0["baseURL"] = "https://DAV.example.com/dav/" },   // duplicate address
            entry { $0["id"] = valid.id.uuidString; $0["baseURL"] = "https://other.example.com/" },   // duplicate id
            entry { $0["id"] = UUID().uuidString; $0.removeValue(forKey: "baseURL") },                // damaged
            entry { $0["id"] = UUID().uuidString; $0["userName"] = "a:b"; $0["baseURL"] = "https://x.example.com/" },
            "garbage", 5,
            entry { $0["id"] = UUID().uuidString; $0["name"] = "B"; $0["baseURL"] = "http://192.168.1.5:5244" },
        ]
        let data = try JSONSerialization.data(withJSONObject: ["webDAVServers": entries])
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)
        #expect(decoded.webDAVServers.map(\.name) == ["A", "B"])
        #expect(decoded.webDAVServers[1].baseURL.absoluteString == "http://192.168.1.5:5244/")
    }

    @Test func removalDeletesThePasswordFirstAndKeepsTheServerWhenThatFails() throws {
        let w = try world()
        var servers = w.servers
        try FlayerWebDAVServer.remove(w.servers[1], from: &servers, passwords: w.store)
        #expect(!servers.contains { $0.id == w.servers[1].id } && w.store.all[w.servers[1].keychainAccount] == nil)
        // A Keychain that refuses to delete: the server stays and the error comes out.
        var kept = w.servers
        #expect(throws: (any Error).self) { try FlayerWebDAVServer.remove(w.servers[0], from: &kept, passwords: UndeletableMediaServerTokenStore("pik-secret")) }
        #expect(kept == w.servers)
    }

    @Test func importAndResetGoThroughTheSameRemoval() throws {
        let w = try world()
        let old = w.servers
        var moved = w.servers[1]
        moved.baseURL = URL(string: "https://evil.example.com/dav")!
        // Dropped ids and entries whose address changed lose their password; unchanged ones keep it.
        var result = FlayerWebDAVServer.reconcile(old: old, new: [moved, w.servers[2]], passwords: w.store)
        #expect(result.failures == 0 && result.servers == [moved, w.servers[2]])
        #expect(w.store.all[w.servers[1].keychainAccount] == nil, "a changed origin must not inherit the password")
        #expect(w.store.all[w.servers[0].keychainAccount] == nil && w.store.all[w.servers[2].keychainAccount] == "bob-secret")
        // Reset: everything goes.
        result = FlayerWebDAVServer.reconcile(old: [w.servers[2]], new: [], passwords: w.store)
        #expect(result.servers.isEmpty && w.store.all[w.servers[2].keychainAccount] == nil)
        // A password that cannot be deleted keeps the old entry instead of orphaning the item.
        let stuck = FlayerWebDAVServer.reconcile(old: [w.servers[0]], new: [], passwords: UndeletableMediaServerTokenStore("x"))
        #expect(stuck.failures == 1 && stuck.servers == [w.servers[0]])
        let stuckChange = FlayerWebDAVServer.reconcile(old: [w.servers[1]], new: [moved], passwords: UndeletableMediaServerTokenStore("x"))
        #expect(stuckChange.servers == [w.servers[1]])
    }

    @Test func aPlaybackSourceNeverCarriesTheAuthorization() async throws {
        let secret = "SECRET-PASSWORD-0123456789"
        let provider = WebDAVDriveProvider(id: "t", displayName: "T", baseURL: URL(string: "https://dav.example.com/dav")!,
                                           credentials: { .init(username: "user01", password: secret) })
        let entry = NetworkShareEntry(url: URL(string: "https://dav.example.com/dav/Movies/Ep%201.mkv")!, name: "Ep 1.mkv", kind: .media, size: 1, modified: nil)
        // The provider could authorize this URL, but the source it hands out has no header at all.
        #expect(provider.authorization(for: entry.url) == basic("user01", secret))
        let source = try await provider.playbackSource(for: entry)
        #expect(source.kind == .url && source.headers.isEmpty && source.url == entry.url && source.title == "Ep 1")
        let json = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
        #expect(!json.lowercased().contains("authorization") && !json.contains(secret) && !json.contains(basic("user01", secret)))
    }

    @Test func driveFilesPersistByTheirDriveIDWithoutAskingTheRegistry() throws {
        var source = MediaSource(url: URL(string: "http://127.0.0.1:8686/Movies/Ep%201.mkv")!, kind: .url, title: "Ep 1")
        source.driveID = "quarkfs"
        source.headers = ["Authorization": "Basic x"]; source.userAgent = "UA"; source.referer = "r"
        let saved = try #require(MediaPersistence.source(source))
        #expect(saved.url == source.url && saved.driveID == "quarkfs" && saved.headers.isEmpty && saved.userAgent == nil && saved.referer == nil && saved.title == "Ep 1")
        for text in ["http://127.0.0.1:8686/Movies/a.mkv?sign=SECRET", "http://127.0.0.1:8686/a.mkv#frag", "https://u:p@dav.pikpak.ai/a.mkv"] {
            var signed = MediaSource(url: URL(string: text)!, kind: .url); signed.driveID = "quarkfs"
            #expect(MediaPersistence.source(signed) == nil, "\(text)")
        }
        var virtual = source; virtual.kind = .virtual
        #expect(MediaPersistence.source(virtual) == nil)
        // A network URL without a driveID is filtered exactly as before: a plain local stream is never persisted.
        source.driveID = nil
        #expect(MediaPersistence.source(source) == nil)
        #expect(MediaPersistence.source(MediaSource(url: URL(string: "https://example.org/a.mp4")!, kind: .url)) == nil)
    }

    @Test func aBareUrlGetsItsDriveIDFromTheRegistryAtThatMoment() throws {
        let w = try world()
        let stable = URL(string: "http://127.0.0.1:8686/Movies/a.mkv")!
        #expect(MediaPersistence.source(forURL: stable, drives: w.registry)?.driveID == "quarkfs")
        #expect(MediaPersistence.source(forURL: stable, drives: RemoteDriveRegistry()) == nil)
        #expect(MediaPersistence.source(forURL: URL(string: "http://127.0.0.1:8686/a.mkv?sign=x")!, drives: w.registry) == nil)
    }

    @Test func olderPlaylistJSONWithoutTheFieldStillDecodes() throws {
        var source = MediaSource(url: URL(string: "https://dav.pikpak.ai/a.mkv")!, kind: .url)
        source.driveID = "webdav:1"
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        #expect(object["driveID"] as? String == "webdav:1")
        object.removeValue(forKey: "driveID")
        let old = try JSONDecoder().decode(MediaSource.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.driveID == nil && old.url == source.url)
        #expect(try JSONDecoder().decode(MediaSource.self, from: JSONEncoder().encode(source)).driveID == "webdav:1")
    }

    @Test func theQuarkProviderClaimsItsPortOnlyWhenInstalledAndSetUp() throws {
        let world = try QuarkWorld()
        let url = URL(string: "http://127.0.0.1:8686/stream.mkv")!
        world.set(installed: false)
        #expect(world.bridge.provider().ownership(of: url) == nil, "not installed: an unrelated local stream is none of its business")
        world.set(installed: true)
        #expect(world.bridge.provider().ownership(of: url) == nil, "installed but never set up")
        try world.writeCredentials()
        #expect(world.bridge.provider().ownership(of: url) != nil)
        // Not claimed means not authorized and not resolved either.
        world.set(installed: false)
        let registry = RemoteDriveRegistry()
        registry.setProviders([world.bridge.provider()], for: .quarkFS)
        #expect(!registry.owns(url) && registry.driveID(of: url) == nil)
        #expect(world.bridge.provider().authorization(for: url) == nil)
    }

    @Test func theQuarkLookupsAreCachedBrieflyAndRefreshedOnDemand() throws {
        let world = try QuarkWorld()
        try world.writeCredentials()
        let reads = Counter(), installs = Counter(), clock = ClockBox()
        let bridge = QuarkFSBridge(credentialsURL: world.credentialsURL, settingsDomain: "flayer.tests.quarkfs.unused",
                                   installedApplication: { _ = installs.next(); return URL(fileURLWithPath: QuarkWorld.bundle) },
                                   readSettings: { _ = reads.next(); return Data(#"{"infusePort": 9001}"#.utf8) }, now: { clock.now })
        let provider = bridge.provider()
        let url = URL(string: "http://127.0.0.1:9001/a.mkv")!
        for _ in 0..<50 { #expect(provider.ownership(of: url) != nil) }
        #expect(reads.count == 1 && installs.count == 1, "50 ownership checks cost one preferences read and one install check")
        clock.advance(1.5)
        _ = provider.ownership(of: url)
        #expect(reads.count == 1)
        clock.advance(1)
        _ = provider.ownership(of: url)
        #expect(reads.count == 2 && installs.count == 2, "expired after the lifetime")
        bridge.refresh()
        _ = provider.ownership(of: url)
        #expect(reads.count == 3, "refresh forgets the cache")
    }
}
}

extension DriveStubSerial {
@Suite("Drive open-time resolution", .serialized)
struct DriveResolveTests {
    private func provider(_ base: String, user: String = "pikuser", password: String = "pik-secret") -> WebDAVDriveProvider {
        WebDAVDriveProvider(id: "t", displayName: "T", baseURL: URL(string: base)!,
                            credentials: { user.isEmpty ? nil : .init(username: user, password: password) },
                            configuration: { DriveStubProtocol.configuration })
    }

    private func source(_ text: String) -> MediaSource { MediaSource(url: URL(string: text)!, kind: .url, title: "a") }

    @Test func aDirectAnswerKeepsTheStableUrlAndAddsTheHeader() async throws {
        DriveStubProtocol.install { _ in .init(status: 206) }
        let drive = provider("http://127.0.0.1:8686/", user: "quarkuser", password: "q")
        let resolved = try await drive.resolve(source("http://127.0.0.1:8686/Movies/a.mkv"))
        #expect(resolved.url.absoluteString == "http://127.0.0.1:8686/Movies/a.mkv")
        #expect(resolved.headers == ["Authorization": basic("quarkuser", "q")])
        let request = try #require(DriveStubProtocol.requests.first)
        #expect(DriveStubProtocol.requests.count == 1 && request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-" && request.value(forHTTPHeaderField: "Authorization") == basic("quarkuser", "q"))
        for status in [200, 416] {
            DriveStubProtocol.install { _ in .init(status: status) }
            #expect(try await drive.resolve(source("http://127.0.0.1:8686/Movies/a.mkv")).headers["Authorization"] != nil, "\(status)")
        }
        #expect(DriveStubProtocol.allMethods.contains("GET") && !DriveStubProtocol.allMethods.contains("HEAD"))
    }

    @Test func theProbeStopsAtTheHeadersAndNeverReadsTheBody() async throws {
        DriveStubProtocol.install { _ in .init(status: 200, holdBody: true) }
        let before = DriveStubProtocol.stoppedCount
        let resolved = try await provider("https://dav.example.com/").resolve(source("https://dav.example.com/big.mkv"))
        #expect(resolved.headers["Authorization"] != nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(DriveStubProtocol.stoppedCount > before, "the transfer was cancelled once the headers were in")
    }

    @Test func aSameOriginRedirectIsFollowedWithTheHeader() async throws {
        DriveStubProtocol.install { request in
            request.url?.path == "/Movies/a.mkv" ? .init(status: 302, location: "/real/a.mkv") : .init(status: 206)
        }
        let drive = provider("https://dav.example.com/")
        let resolved = try await drive.resolve(source("https://dav.example.com/Movies/a.mkv"))
        #expect(resolved.url.absoluteString == "https://dav.example.com/real/a.mkv")
        #expect(resolved.headers["Authorization"] == basic("pikuser", "pik-secret"))
        #expect(DriveStubProtocol.requests.map { $0.url?.path } == ["/Movies/a.mkv", "/real/a.mkv"])
        #expect(DriveStubProtocol.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") != nil })
        DriveStubProtocol.install { _ in .init(status: 302, location: "/loop") }
        await #expect(throws: FlayerError.self) { _ = try await drive.resolve(source("https://dav.example.com/Movies/a.mkv")) }
        #expect(DriveStubProtocol.requests.count == 4)
    }

    @Test func aSameOriginRedirectOutsideTheBasePathIsAnError() async throws {
        let scoped = provider("https://dav.example.com/dav")
        DriveStubProtocol.install { request in request.url?.path == "/dav/a.mkv" ? .init(status: 302, location: "/other/a.mkv") : .init(status: 206) }
        do { _ = try await scoped.resolve(source("https://dav.example.com/dav/a.mkv")); Issue.record("must be refused") }
        catch let error as FlayerError { #expect(error.category == .network) }
        #expect(DriveStubProtocol.requests.count == 1, "the outside target is never requested")
    }

    @Test func aCrossOriginRedirectUsesTheNewUrlWithoutTheHeader() async throws {
        let signed = "https://dl-1.example.net/f/a.mkv?expire=1&sign=SECRETSIGN"
        DriveStubProtocol.install { request in request.url?.host == "dav.example.com" ? .init(status: 302, location: signed) : .init(status: 500) }
        let drive = provider("https://dav.example.com/")
        let stable = source("https://dav.example.com/Movies/a.mkv")
        let resolved = try await drive.resolve(stable)
        #expect(resolved.url.absoluteString == signed && resolved.headers.isEmpty && resolved.title == "a")
        #expect(stable.url.absoluteString == "https://dav.example.com/Movies/a.mkv")
        #expect(DriveStubProtocol.requests.count == 1 && DriveStubProtocol.requests[0].url?.host == "dav.example.com")
        let json = String(decoding: try JSONEncoder().encode(stable), as: UTF8.self)
        #expect(!json.contains("SECRETSIGN") && !json.lowercased().contains("authorization"))
    }

    @Test func plainHttpAcrossOriginsIsRejectedUnlessTheProviderIsOnLoopback() async throws {
        let target = "http://cdn.example.net/a.mkv?sign=SECRETSIGN"
        DriveStubProtocol.install { _ in .init(status: 302, location: target) }
        for base in ["https://dav.example.com/", "http://192.168.1.9:5244/"] {
            do { _ = try await provider(base).resolve(source(base + "a.mkv")); Issue.record("must be rejected: \(base)") }
            catch let error as FlayerError {
                #expect(error.category == .network)
                #expect(!(error.message + (error.detail ?? "")).contains("SECRETSIGN"))
            }
        }
        let local = try await provider("http://127.0.0.1:8686/").resolve(source("http://127.0.0.1:8686/a.mkv"))
        #expect(local.url.absoluteString == target && local.headers.isEmpty)
        DriveStubProtocol.install { _ in .init(status: 302, location: "ftp://cdn.example.net/a.mkv?sign=SECRETSIGN") }
        await #expect(throws: FlayerError.self) { _ = try await provider("http://127.0.0.1:8686/").resolve(source("http://127.0.0.1:8686/a.mkv")) }
    }

    @Test func statusErrorsAreMappedWithoutCredentials() async throws {
        let drive = provider("https://dav.example.com/")
        let table: [(Int, FlayerError.Category)] = [(401, .permissionDenied), (403, .permissionDenied), (404, .fileNotFound), (500, .network), (502, .network)]
        for (status, category) in table {
            DriveStubProtocol.install { _ in .init(status: status) }
            do { _ = try await drive.resolve(source("https://dav.example.com/a.mkv")); Issue.record("\(status)") }
            catch let error as FlayerError {
                #expect(error.category == category, "\(status)")
                #expect(!(error.message + (error.detail ?? "")).contains("pik-secret"))
            }
        }
        DriveStubProtocol.install { _ in .init(status: 500) }
        let other = source("https://other.example.org/a.mkv")
        #expect(try await drive.resolve(other) == other && DriveStubProtocol.requests.isEmpty)
        #expect(!DriveStubProtocol.allMethods.contains("HEAD"))
    }

    @Test func anAnonymousServerGetsNoHeader() async throws {
        DriveStubProtocol.install { _ in .init(status: 200) }
        let resolved = try await provider("http://192.168.1.9:5244/", user: "").resolve(source("http://192.168.1.9:5244/a.mkv"))
        #expect(resolved.headers.isEmpty && DriveStubProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func aRealServerRedirectIsDeliveredNotFollowed() async throws {
        let cdn = try LoopbackHTTPServer { _ in .init(status: 200, body: Data("cdn".utf8)) }
        let cdnOrigin = try await cdn.start()
        let drive = try LoopbackHTTPServer { _ in .notFound }
        let origin = try await drive.start()
        let directory = try tempDirectory()
        defer { cdn.stop(); drive.stop(); try? FileManager.default.removeItem(at: directory) }
        drive.setRoute { request in
            request.path == "/a.mkv" ? .redirect(cdnOrigin.appendingPathComponent("f/a.mkv").absoluteString, status: 302)
                : request.path == "/direct.mkv" ? .init(status: 200, body: Data("x".utf8)) : .notFound
        }
        let provider = WebDAVDriveProvider(id: "t", displayName: "T", baseURL: origin, credentials: { .init(username: "u", password: fakePassword) },
                                           downloadDirectory: { directory })
        let moved = try await provider.resolve(MediaSource(url: origin.appendingPathComponent("a.mkv"), kind: .url))
        #expect(moved.url == cdnOrigin.appendingPathComponent("f/a.mkv") && moved.headers.isEmpty)
        #expect(cdn.requests.isEmpty)
        let direct = try await provider.resolve(MediaSource(url: origin.appendingPathComponent("direct.mkv"), kind: .url))
        #expect(direct.headers["Authorization"] == basic("u", fakePassword))
        #expect(drive.requests.allSatisfy { $0.method == "GET" && $0.header("range") == "bytes=0-" })
        // A subtitle download follows the redirect to the CDN and leaves the header at home.
        let saved = try await provider.downloadSubtitle(NetworkShareEntry(url: origin.appendingPathComponent("a.mkv"), name: "a.srt", kind: .subtitle, size: nil, modified: nil))
        let savedBytes = try Data(contentsOf: saved)
        #expect(saved.path.hasPrefix(directory.path) && savedBytes == Data("cdn".utf8))
        #expect(cdn.requests.count == 1 && cdn.requests[0].header("authorization") == nil)
    }
}
}

/// What a fake drive was asked to do.
private final class DriveCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _folders: [RemoteDriveFolder] = [], _actions: [String] = []
    var folders: [RemoteDriveFolder] { lock.lock(); defer { lock.unlock() }; return _folders }
    var actions: [String] { lock.lock(); defer { lock.unlock() }; return _actions }
    func listed(_ folder: RemoteDriveFolder) { lock.lock(); _folders.append(folder); lock.unlock() }
    func performed(_ id: String) { lock.lock(); _actions.append(id); lock.unlock() }
}

/// A scripted drive for the browser state.
private struct FakeDrive: RemoteDriveProvider {
    var calls = DriveCalls()
    var id = "fake"
    var displayName = "Fake Drive"
    var availability: RemoteDriveAvailability = .ready
    var footnote: String? = "note"
    var preparingNote: String?
    var tree: [URL: [NetworkShareEntry]] = [:]
    var failure: FlayerError?
    var mapped: RemoteDriveIssue?
    var subtitleDirectory: URL = FileManager.default.temporaryDirectory
    var delay: TimeInterval = 0

    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: Self.root) }
    static let root = URL(string: "http://127.0.0.1:8686/")!

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        calls.listed(folder)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        if let failure { throw failure }
        return tree[folder.url] ?? []
    }
    func performIssueAction(_ id: String) async throws { calls.performed(id) }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        return MediaSource(url: entry.url, kind: .url, title: entry.name)
    }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        let file = subtitleDirectory.appendingPathComponent(UUID().uuidString + "-" + entry.name)
        try Data("1\n00:00:00,000 --> 00:00:01,000\nhi\n".utf8).write(to: file)
        return file
    }
    func ownership(of url: URL) -> Int? { url.host == "127.0.0.1" ? 0 : nil }
    func issue(for error: FlayerError) -> RemoteDriveIssue? { mapped }
}

@MainActor private final class Recorder {
    var opened: [FlayerOpenRequest] = [], subtitles: [URL] = [], dismissed = 0, apps: [String] = []
    var verified: [(URL, String, String)] = [], stored: [(FlayerWebDAVServer, String)] = [], saved: [FlayerWebDAVServer] = []
    var verifyError: Error?
    var existing: [FlayerWebDAVServer] = []
    var drives: [FakeDrive] = []
}

@Suite("NAS browser remote drives", .serialized)
@MainActor struct NASRemoteDriveTests {
    private func entry(_ path: String, _ kind: NetworkShareEntry.Kind) -> NetworkShareEntry {
        let url = URL(string: "http://127.0.0.1:8686" + path)!
        return NetworkShareEntry(url: url, name: url.lastPathComponent, kind: kind, size: 1, modified: nil)
    }

    private func make(_ drives: [FakeDrive], _ recorder: Recorder, playlist: PlaylistStore? = nil,
                      verify: (@MainActor (URL, String, String) async throws -> Void)? = nil) throws -> NASBrowserState {
        let dir = try tempDirectory()
        recorder.drives = drives
        let environment = NASBrowserEnvironment(
            mounter: FakeShareMounter(mountPoint: dir), playlist: playlist ?? PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")),
            open: { recorder.opened.append($0) }, openItem: { _, _ in },
            loadSubtitle: { recorder.subtitles.append($0) },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID) },
            probe: { _ in throw CancellationError() }, dismiss: { recorder.dismissed += 1 },
            drives: { recorder.drives }, openApplication: { recorder.apps.append($0) },
            verifyWebDAV: { url, user, password in
                recorder.verified.append((url, user, password))
                if let verify { try await verify(url, user, password) }
                if let error = recorder.verifyError { throw error }
            },
            storeWebDAVPassword: { server, password in recorder.stored.append((server, password)) },
            savedWebDAVServers: { recorder.existing })
        return NASBrowserState(environment: environment)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<250 { if predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }

    private func tree() -> [URL: [NetworkShareEntry]] {
        [FakeDrive.root: [entry("/Season%201/", .folder), entry("/Ep%202.mkv", .media), entry("/Ep%2010.mkv", .media), entry("/Ep%202.srt", .subtitle), entry("/list.m3u", .media)],
         URL(string: "http://127.0.0.1:8686/Season%201/")!: [entry("/Season%201/Inner.mp4", .media)]]
    }

    @Test func browsingNavigatingAndPlayingTheQueue() async throws {
        let recorder = Recorder()
        let dir = try tempDirectory()
        let playlist = PlaylistStore(fileURL: dir.appendingPathComponent("queue.json"))
        let state = try make([FakeDrive(tree: tree(), subtitleDirectory: dir)], recorder, playlist: playlist)
        state.refreshDrives()
        #expect(state.driveRows.map(\.title) == ["Fake Drive"])
        state.selectDrive("fake")
        #expect(state.selection == .drive("fake") && state.footnote == "note")
        try await wait { !state.loading && state.files.count == 5 }
        #expect(state.path.map(\.title) == ["Fake Drive"])
        state.activate(try #require(state.files.first { $0.kind == .folder }))
        try await wait { !state.loading && state.files.map(\.name) == ["Inner.mp4"] }
        #expect(state.path.count == 2)
        state.navigate(to: 0)
        try await wait { !state.loading && state.files.count == 5 }
        state.reload()
        try await wait { !state.loading && state.files.count == 5 }

        state.activate(try #require(state.files.first { $0.kind == .subtitle }))
        try await wait { !recorder.subtitles.isEmpty }
        #expect(recorder.subtitles.first?.lastPathComponent.hasSuffix("Ep 2.srt") == true && recorder.opened.isEmpty)
        #expect(FileManager.default.fileExists(atPath: try #require(recorder.subtitles.first).path))

        let chosen = try #require(state.files.first { $0.name == "Ep 10.mkv" })
        state.activate(chosen)
        try await wait { recorder.dismissed == 1 }
        guard case .url(let url)? = recorder.opened.first?.source else { Issue.record("opens as a .url"); return }
        #expect(url == chosen.url && recorder.opened.count == 1)
        // The queue holds the media siblings (no playlist file), without headers, with the chosen file current.
        #expect(playlist.items.map(\.url.lastPathComponent) == ["Ep 2.mkv", "Ep 10.mkv"] || playlist.items.map(\.url.lastPathComponent) == ["Ep 10.mkv", "Ep 2.mkv"])
        #expect(playlist.items.allSatisfy { $0.headers.isEmpty })
        #expect(playlist.currentItem?.url == chosen.url)
    }

    @Test func anIdAddressedFolderKeepsItsItemID() async throws {
        let recorder = Recorder()
        var folder = entry("/Season%201/", .folder)
        folder.itemID = "folder-77"
        let child = URL(string: "http://127.0.0.1:8686/Season%201/")!
        let drive = FakeDrive(tree: [FakeDrive.root: [folder], child: [entry("/Season%201/Inner.mp4", .media)]])
        let state = try make([drive], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 1 }
        #expect(drive.calls.folders.last?.itemID == nil)
        state.activate(try #require(state.files.first))
        try await wait { !state.loading && state.files.map(\.name) == ["Inner.mp4"] }
        #expect(drive.calls.folders.last == RemoteDriveFolder(url: child, itemID: "folder-77"))
        #expect(state.path.last?.target == .remote(RemoteDriveFolder(url: child, itemID: "folder-77")))
        state.reload()
        try await wait { !state.loading && drive.calls.folders.count == 3 }
        #expect(drive.calls.folders.last?.itemID == "folder-77")
        // Existing initialisers keep working: no itemID by default.
        #expect(entry("/a.mkv", .media).itemID == nil)
    }

    @Test func aProviderHandledIssueActionRunsAndThenReloads() async throws {
        let recorder = Recorder()
        let action = RemoteDriveIssue.Action(id: "relogin", title: "重新登录")
        let issue = RemoteDriveIssue(message: "登录已失效", action: action)
        var drive = FakeDrive(failure: FlayerError(category: .permissionDenied, message: "x"), mapped: issue)
        drive.tree = tree()
        let state = try make([drive], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.driveIssue != nil }
        #expect(state.driveIssue == issue && drive.calls.folders.count == 1)
        state.runDriveIssueAction()
        try await wait { drive.calls.actions == ["relogin"] && drive.calls.folders.count == 2 && !state.loading }
        #expect(state.selection == .drive("fake"))
        // A drive without an action has nothing to run.
        let plain = FakeDrive(failure: FlayerError(category: .network, message: "x"), mapped: RemoteDriveIssue(message: "m"))
        let other = try make([plain], recorder)
        other.selectDrive("fake")
        try await wait { !other.loading && other.driveIssue != nil }
        other.runDriveIssueAction()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(plain.calls.actions.isEmpty && plain.calls.folders.count == 1)
    }

    @Test func aPlaylistFileIsNeverOpenedOrQueued() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(tree: tree())], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        state.activate(try #require(state.files.first { $0.name == "list.m3u" }))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(recorder.opened.isEmpty && recorder.dismissed == 0)
    }

    @Test func aSecondClickWhileOneIsRunningOpensOnlyOnce() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(tree: tree(), delay: 0.15)], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        let chosen = try #require(state.files.first { $0.name == "Ep 10.mkv" })
        state.activate(chosen); state.activate(chosen)
        try await wait { recorder.dismissed >= 1 }
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(recorder.opened.count == 1 && recorder.dismissed == 1)
        // The same holds for subtitles.
        let subtitle = try #require(state.files.first { $0.kind == .subtitle })
        state.activate(subtitle); state.activate(subtitle)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(recorder.subtitles.count == 1)
    }

    @Test func driveIssuesOfferTheirButtons() async throws {
        let recorder = Recorder()
        let down = RemoteDriveIssue(message: "QuarkFS 没有运行", openApplicationBundleID: "com.holmes.QuarkFS")
        let state = try make([FakeDrive(failure: FlayerError(category: .network, message: "x", recoveries: [.retry]), mapped: down)], recorder)
        state.selectDrive("fake")
        try await wait { !state.loading && state.error != nil }
        #expect(state.driveIssue == down && state.error == "QuarkFS 没有运行")
        state.openDriveApplication()
        #expect(recorder.apps == ["com.holmes.QuarkFS"])
        state.retry()
        try await wait { !state.loading && state.error != nil }
        #expect(state.driveIssue == down)
        let plain = try make([FakeDrive(failure: FlayerError(category: .network, message: "x"))], recorder)
        plain.selectDrive("fake")
        try await wait { !plain.loading && plain.error != nil }
        #expect(plain.driveIssue == nil && plain.error == "x")
        let denied = try make([FakeDrive(failure: FlayerError(category: .permissionDenied, message: "没有权限"))], recorder)
        denied.selectDrive("fake")
        try await wait { !denied.loading && denied.error != nil }
        #expect(denied.error == "没有权限")
    }

    @Test func theStartingNoteShowsWhileTheDriveStartsAndClearsAfterwards() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(preparingNote: "正在启动 QuarkFS…", tree: tree(), delay: 0.15)], recorder)
        state.selectDrive("fake")
        #expect(state.driveNote == "正在启动 QuarkFS…" && state.loading)
        try await wait { !state.loading && state.files.count == 5 }
        #expect(state.driveNote == nil)
        // Picking another place cancels the wait.
        state.reload(); #expect(state.driveNote == "正在启动 QuarkFS…")
        state.selectVolume(FileManager.default.temporaryDirectory)
        #expect(state.driveNote == nil)
    }

    @Test func aDriveThatNeedsAttentionIsNotListedAndHiddenOnesAreNotShown() async throws {
        let recorder = Recorder()
        let upgrade = RemoteDriveIssue(message: "需要 QuarkFS 1.1.3 或更高版本，并且至少打开过一次。")
        let state = try make([FakeDrive(availability: .needsAttention(upgrade)), FakeDrive(id: "gone", displayName: "Gone", availability: .hidden)], recorder)
        state.refreshDrives()
        #expect(state.driveRows.map(\.id) == ["fake"])
        state.selectDrive("fake")
        #expect(state.driveIssue == upgrade && state.path.isEmpty && !state.loading && state.files.isEmpty)
        state.retry()
        #expect(state.driveIssue == upgrade)
    }

    @Test func whenTheOpenDriveDisappearsTheSelectionAndListAreCleared() async throws {
        let recorder = Recorder()
        let state = try make([FakeDrive(tree: tree())], recorder)
        state.refreshDrives(); state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        let stale = try #require(state.files.first { $0.kind == .folder })
        recorder.drives = []
        state.refreshDrives()
        #expect(state.selection == nil && state.path.isEmpty && state.files.isEmpty && state.driveRows.isEmpty)
        // A late click on a row of the removed drive does nothing (and never reaches the SMB branch).
        state.activate(stale)
        #expect(state.selection == nil && state.path.isEmpty && !state.loading && recorder.opened.isEmpty)
        // Removed between the click and the action.
        recorder.drives = [FakeDrive(tree: tree())]
        state.refreshDrives(); state.selectDrive("fake")
        try await wait { !state.loading && state.files.count == 5 }
        recorder.drives = []
        state.activate(try #require(state.files.first { $0.kind == .media }))
        #expect(state.selection == nil && state.files.isEmpty && recorder.opened.isEmpty)
    }

    @Test func addingAServerVerifiesBeforeAnythingIsSaved() async throws {
        let recorder = Recorder()
        let state = try make([], recorder)
        state.openWebDAVForm(pikPak: true)
        #expect(state.form == .webdav && state.webDAVDraft == NASBrowserState.pikPakDraft)

        recorder.verifyError = FlayerError(category: .permissionDenied, message: "用户名或密码不正确")
        state.submitWebDAV(name: "PikPak", address: "https://dav.pikpak.ai/", userName: "pikuser", password: "pik-secret") { recorder.saved.append($0) }
        try await wait { !state.loading && state.error != nil }
        #expect(state.error == "用户名或密码不正确" && recorder.stored.isEmpty && recorder.saved.isEmpty)
        #expect(recorder.verified.count == 1 && recorder.verified[0].0.absoluteString == "https://dav.pikpak.ai/")

        for (address, user, password) in [("http://dav.example.com/", "u", "p"), ("https://user:pw@dav.example.com/", "u", "p"),
                                          ("https://dav.example.com/", "u", ""), ("https://dav.example.com/", "", "p")] {
            state.submitWebDAV(name: "", address: address, userName: user, password: password) { recorder.saved.append($0) }
            #expect(state.error != nil, "\(address)")
        }
        #expect(recorder.verified.count == 1 && recorder.saved.isEmpty)

        recorder.verifyError = nil
        state.submitWebDAV(name: "PikPak", address: "https://dav.pikpak.ai/", userName: "pikuser", password: "pik-secret") { recorder.saved.append($0) }
        try await wait { !recorder.saved.isEmpty }
        let server = try #require(recorder.saved.first)
        #expect(server.name == "PikPak" && server.userName == "pikuser" && server.baseURL.absoluteString == "https://dav.pikpak.ai/")
        #expect(recorder.stored.count == 1 && recorder.stored[0].0.id == server.id && recorder.stored[0].1 == "pik-secret")
        #expect(!String(decoding: try JSONEncoder().encode(server), as: UTF8.self).contains("pik-secret"))
    }

    @Test func aDuplicateAddressIsRefusedBeforeTheNetworkIsTouched() async throws {
        let recorder = Recorder()
        recorder.existing = [FlayerWebDAVServer(name: "AList", baseURL: URL(string: "https://alist.example.com:5244/dav")!, userName: "a")]
        let state = try make([], recorder)
        state.openWebDAVForm()
        for address in ["https://alist.example.com:5244/dav", "https://ALIST.example.com:5244/dav/", "alist.example.com:5244/dav"] {
            state.submitWebDAV(name: "x", address: address, userName: "u", password: "p") { recorder.saved.append($0) }
            #expect(state.error == "已经添加过这个服务器", "\(address)")
        }
        #expect(recorder.verified.isEmpty && recorder.saved.isEmpty)
        state.submitWebDAV(name: "x", address: "https://alist.example.com:5244/other", userName: "u", password: "p") { recorder.saved.append($0) }
        try await wait { !recorder.saved.isEmpty }
    }

    @Test func anAnonymousServerStoresNoPassword() async throws {
        let recorder = Recorder()
        let state = try make([], recorder)
        state.openWebDAVForm()
        #expect(state.webDAVDraft == .init(name: "", address: "", isPikPak: false))
        state.submitWebDAV(name: "", address: "192.168.1.9:5244", userName: "", password: "") { recorder.saved.append($0) }
        try await wait { !recorder.saved.isEmpty }
        #expect(recorder.saved[0].userName.isEmpty && recorder.saved[0].baseURL.absoluteString == "http://192.168.1.9:5244/")
        #expect(recorder.saved[0].name == "192.168.1.9" && recorder.stored.isEmpty && recorder.verified[0].1.isEmpty)
    }

    @Test func leavingTheFormAbandonsAVerificationInFlight() async throws {
        let recorder = Recorder()
        let gate = NASTestGate()
        let state = try make([], recorder, verify: { _, _, _ in await gate.wait() })
        state.openWebDAVForm()
        state.submitWebDAV(name: "", address: "https://dav.example.com/", userName: "u", password: "p") { recorder.saved.append($0) }
        #expect(state.loading)
        state.form = nil
        gate.open()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(recorder.stored.isEmpty && recorder.saved.isEmpty && !state.loading)
    }
}

/// Opens the file of a real (loopback) server and answers `resolve` with a different, signed address.
private final class OwnerProvider: RemoteDriveProvider, @unchecked Sendable {
    let id = "tests.owner"
    let displayName = "Owner"
    let origin: URL
    let signed: URL
    let counter = Counter()
    let ownershipChecks = Counter()
    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: origin) }
    init(origin: URL, signed: URL) { self.origin = origin; self.signed = signed }
    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        var source = MediaSource(url: entry.url, kind: .url); source.driveID = id; return source
    }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw CancellationError() }
    func ownership(of url: URL) -> Int? { _ = ownershipChecks.next(); return url.host == origin.host && url.port == origin.port ? 0 : nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource {
        _ = counter.next()
        var resolved = source
        resolved.url = signed
        resolved.headers["Authorization"] = "Basic fake-resolved"
        return resolved
    }
}

/// 0.5 s of silence as a WAV file.
private let silentWAV: Data = {
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    let samples = 4000
    data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + samples * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
    put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(8000)); put(UInt32(16000)); put(UInt16(2)); put(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); put(UInt32(samples * 2)); data.append(Data(count: samples * 2))
    return data
}()

@Suite("Coordinator and drive resolution", .serialized)
@MainActor struct CoordinatorDriveTests {
    private func coordinator(_ dir: URL) -> PlaybackCoordinator {
        PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
                            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
                            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
    }

    private func wavServer() async throws -> (LoopbackHTTPServer, URL) {
        let server = try LoopbackHTTPServer { request in
            request.path == "/resolved/a.wav" && request.header("authorization") == "Basic fake-resolved" ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: silentWAV) : .notFound
        }
        return (server, try await server.start())
    }

    @Test func onlyOwnedNetworkSourcesAreResolvedAndTheStableSourceIsKept() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = coordinator(dir)
        defer { c.library.close() }
        let origin = URL(string: "http://127.0.0.1:8686")!
        let owner = OwnerProvider(origin: origin, signed: URL(string: "https://cdn.example.net/a.mkv?sign=SECRETSIGN")!)
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        c.drives = registry
        let stable = origin.appendingPathComponent("Movies/Ep 1.mkv")
        let source = MediaSource(url: stable, kind: .url)
        let engine = try await c.engineSource(for: source, token: 0)
        #expect(engine.url == owner.signed && engine.headers["Authorization"] == "Basic fake-resolved")
        #expect(engine.title == "Ep 1.mkv", "the stable file name, not the CDN's")
        #expect(source.url == stable && source.headers.isEmpty)
        #expect(try await c.engineSource(for: source, token: 0).url == owner.signed && owner.counter.count == 2)
        let local = MediaSource(url: URL(fileURLWithPath: "/tmp/a.mkv"))
        #expect(try await c.engineSource(for: local, token: 0) == local)
        let other = MediaSource(url: URL(string: "https://example.org/a.mkv")!, kind: .url)
        #expect(try await c.engineSource(for: other, token: 0) == other)
        var virtual = source; virtual.kind = .virtual
        #expect(try await c.engineSource(for: virtual, token: 0) == virtual && owner.counter.count == 2)
    }

    @Test func airPlayKnowsADriveFileNeedsMoreThanItsUrl() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = coordinator(dir)
        defer { c.library.close() }
        let origin = URL(string: "http://127.0.0.1:8686")!
        let registry = RemoteDriveRegistry()
        registry.setProviders([OwnerProvider(origin: origin, signed: origin)], for: RemoteDriveGroup("tests.owner"))
        c.drives = registry
        let drive = MediaSource(url: origin.appendingPathComponent("a.mp4"), kind: .url)
        #expect(c.airPlayFacts(for: drive, isLiveRoom: false).requiresHeaders)
        #expect(!c.airPlayFacts(for: MediaSource(url: URL(string: "https://example.org/a.mp4")!, kind: .url), isLiveRoom: false).requiresHeaders)
        #expect(!c.airPlayFacts(for: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mp4")), isLiveRoom: false).requiresHeaders)
        // With no drive registered the same URL needs nothing special.
        c.drives = RemoteDriveRegistry()
        #expect(!c.airPlayFacts(for: drive, isLiveRoom: false).requiresHeaders)
    }

    private func driveFile(_ owner: OwnerProvider, _ url: URL) async throws -> MediaSource {
        try await owner.playbackSource(for: NetworkShareEntry(url: url, name: url.lastPathComponent, kind: .media, size: nil, modified: nil))
    }

    @Test func mpvReceivesTheResolvedSourceAndPersistedStateKeepsTheStableOne() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        // The stable name has an extension the live-webpage resolver would claim: a drive URL skips it.
        let stable = origin.appendingPathComponent("stable/Episode.rmvb")
        let signed = URL(string: origin.absoluteString + "/resolved/a.wav?expire=1&sign=SECRETSIGN")!
        let owner = OwnerProvider(origin: origin, signed: signed)
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        c.playlist.load(sources: [try await driveFile(owner, stable), try await driveFile(owner, origin.appendingPathComponent("stable/Next.rmvb"))])
        for round in 1...2 {
            server.clearRequests()
            // The player opens by URL, as the queue's Next and a history entry do.
            try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
            #expect(owner.counter.count == round, "every open resolves again")
            let requests = server.requests
            #expect(!requests.isEmpty && requests.allSatisfy { $0.path == "/resolved/a.wav" }, "\(requests.map(\.path))")
            #expect(requests.allSatisfy { $0.header("authorization") == "Basic fake-resolved" })
            #expect(c.originalSource?.url == stable && c.originalSource?.headers.isEmpty == true && c.originalSource?.driveID == owner.id)
            #expect(c.model.media?.sourceURL == stable && c.model.media?.title == "Episode.rmvb")
            #expect(c.playlist.currentItem?.url == stable)
        }
        c.playlist.flush(); c.library.close()
        #expect(c.library.history.contains { $0.url == stable }, "history records the stable drive file")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        var found = false
        for file in files {
            let bytes = try Data(contentsOf: file)
            for secret in ["fake-resolved", "SECRETSIGN", "resolved/a.wav", "Authorization"] {
                #expect(bytes.range(of: Data(secret.utf8)) == nil, "\(file.lastPathComponent) holds \(secret)")
            }
            if bytes.range(of: Data("stable/Episode.rmvb".utf8)) != nil { found = true }
        }
        #expect(found, "the stable URL is persisted")
        let playlist = try Data(contentsOf: dir.appendingPathComponent("playlist.json"))
        #expect(playlist.range(of: Data("Episode.rmvb".utf8)) != nil && playlist.range(of: Data("Next.rmvb".utf8)) != nil)
        await c.shutdown()
    }

    @Test func savingThePlaylistNeverAsksTheRegistry() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = URL(string: "http://127.0.0.1:8686")!
        let owner = OwnerProvider(origin: origin, signed: origin)
        let group = RemoteDriveGroup("tests.counting." + UUID().uuidString)
        RemoteDriveRegistry.live.setProviders([owner], for: group)
        defer { RemoteDriveRegistry.live.removeProviders(for: group) }
        let store = PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"))
        var items: [MediaSource] = []
        for index in 0..<30 {
            var item = MediaSource(url: origin.appendingPathComponent("Movies/\(index).mkv"), kind: .url); item.driveID = owner.id
            items.append(item)
        }
        items.append(MediaSource(url: URL(string: "http://example.org/stream.mkv")!, kind: .url))
        store.load(sources: items)
        store.saveNow()
        #expect(owner.ownershipChecks.count == 0, "persistence is decided by the driveID alone")
        #expect(try Data(contentsOf: dir.appendingPathComponent("playlist.json")).range(of: Data("29.mkv".utf8)) != nil)
    }

    @Test func aRemovedDriveKeepsItsQueuedItemsAndOpeningThemSaysSo() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        let group = RemoteDriveGroup("tests.owner")
        registry.setProviders([owner], for: group)
        let c = coordinator(dir)
        c.drives = registry
        let stable = origin.appendingPathComponent("stable/Episode.mkv")
        let plain = MediaSource(url: URL(string: "http://example.org/stream.mkv")!, kind: .url)
        c.playlist.load(sources: [try await driveFile(owner, stable), plain])
        // The drive is removed (a saved server deleted) after the queue was built.
        registry.removeProviders(for: group)
        c.playlist.saveNow()
        let saved = try Data(contentsOf: dir.appendingPathComponent("playlist.json"))
        #expect(saved.range(of: Data("Episode.mkv".utf8)) != nil, "the drive item is still in the saved playlist")
        #expect(saved.range(of: Data("stream.mkv".utf8)) == nil, "a plain http URL without a driveID is still not persisted")
        do { try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv)); Issue.record("must fail") }
        catch let error as FlayerError {
            #expect(error.category == .fileNotFound && error.message == "这个网盘已不再配置，请重新添加后再试")
        }
        #expect(server.requests.isEmpty)
        c.library.close()
        await c.shutdown()
    }

    @Test func aStreamOfAnUninstalledQuarkFSOpensAsBeforeAndIsNotPersisted() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let world = try QuarkWorld()
        world.set(installed: false)
        let registry = RemoteDriveRegistry()
        registry.setProviders([world.bridge.provider()], for: .quarkFS)
        let c = coordinator(dir)
        c.drives = registry
        let url = origin.appendingPathComponent("resolved/a.wav")
        let quarkURL = URL(string: "http://127.0.0.1:8686/a.wav")!
        #expect(!registry.owns(url) && !registry.owns(quarkURL))
        let source = MediaSource(url: url, kind: .url)
        #expect(try await c.engineSource(for: source, token: 0) == source)
        #expect(MediaPersistence.source(source) == nil && !c.airPlayFacts(for: source, isLiveRoom: false).requiresHeaders)
        // The same URL on a machine where QuarkFS is installed and set up is its own.
        world.set(installed: true); try world.writeCredentials()
        registry.setProviders([world.bridge.provider()], for: .quarkFS)
        #expect(registry.owns(quarkURL) && !registry.owns(url), "only its own port")
        c.library.close()
        await c.shutdown()
    }

    @Test func theMpvDiagnosticLogRefusesCredentialedDriveFilesButNotPlainOnes() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        c.diagnosticLogEnabled = { true }
        do { try await c.open(.init(source: .url(origin.appendingPathComponent("stable/a.wav")), autoplay: false, enginePreference: .mpv)); Issue.record("must be refused") }
        catch let error as FlayerError { #expect(error.category == .permissionDenied && error.detail == "FLAYER_MPV_LOG_FILE") }
        #expect(server.requests.isEmpty, "mpv never saw the address")
        // A source no drive owns resolves to itself, diagnostic log or not, so nothing is refused for it.
        c.drives = RemoteDriveRegistry()
        let plain = MediaSource(url: origin.appendingPathComponent("stable/a.wav"), kind: .url)
        let engine = try await c.engineSource(for: plain, token: 0)
        #expect(engine == plain && engine.headers.isEmpty)
        c.library.close()
        await c.shutdown()
    }

    @Test func aCredentialedPlainHttpDriveFileNeverGoesThroughTheConfiguredProxy() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        let other = try LoopbackHTTPServer { _ in .notFound }
        let otherOrigin = try await other.start()
        defer { server.stop(); other.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        // A proxy nobody listens on: using it would fail the open.
        c.configuration.httpProxy = "http://127.0.0.1:1"
        try await c.open(.init(source: .url(origin.appendingPathComponent("stable/a.wav")), autoplay: false, enginePreference: .mpv))
        let core = try #require(c.mpv)
        #expect(try await core.propertyString("http-proxy") == "", "no proxy for the credentialed load")
        #expect(!server.requests.isEmpty && server.requests.allSatisfy { $0.header("authorization") == "Basic fake-resolved" })
        // The next, ordinary load gets the configured proxy back (and fails here, as the proxy is dead).
        _ = try? await c.open(.init(source: .url(otherOrigin.appendingPathComponent("plain.wav")), autoplay: false, enginePreference: .mpv))
        #expect(try await core.propertyString("http-proxy") == "http://127.0.0.1:1")
        c.library.close()
        await c.shutdown()
    }

    @Test func theProxyValueFollowsTheSharedPredicate() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = coordinator(dir)
        defer { c.library.close() }
        let origin = URL(string: "http://192.168.1.9:5244")!
        let registry = RemoteDriveRegistry()
        registry.setProviders([OwnerProvider(origin: origin, signed: origin)], for: RemoteDriveGroup("tests.owner"))
        c.drives = registry
        c.configuration.httpProxy = "http://proxy.example.com:3128"
        var drive = MediaSource(url: origin.appendingPathComponent("a.mkv"), kind: .url)
        #expect(c.mpvProxy(for: drive, stable: drive) == "http://proxy.example.com:3128", "no header, nothing to protect")
        drive.headers["Authorization"] = "Basic x"
        #expect(c.mpvProxy(for: drive, stable: drive) == "", "private http with a credential")
        var cdn = MediaSource(url: URL(string: "https://dl.example.net/a.mkv?sign=x")!, kind: .url)
        #expect(c.mpvProxy(for: cdn, stable: drive) == "http://proxy.example.com:3128", "https may use the proxy")
        cdn.headers["Authorization"] = "Basic x"
        #expect(c.mpvProxy(for: cdn, stable: drive) == "http://proxy.example.com:3128", "https tunnels the header")
        // A source no drive owns keeps the behaviour it always had, whatever headers it has.
        var plain = MediaSource(url: URL(string: "http://example.org/a.mkv")!, kind: .url)
        plain.headers["Authorization"] = "Bearer y"
        #expect(c.mpvProxy(for: plain, stable: plain) == "http://proxy.example.com:3128")
        #expect(c.mpvProxy(for: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mkv")), stable: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mkv"))) == "")
        c.configuration.httpProxy = nil
        #expect(c.mpvProxy(for: plain, stable: plain) == "")
    }

    @Test func theSystemEngineRefusesACredentialedHttpDriveFileWhenASystemProxyApplies() async throws {
        let dir = try tempDirectory()
        let (server, origin) = try await wavServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let owner = OwnerProvider(origin: origin, signed: origin.appendingPathComponent("resolved/a.wav"))
        let registry = RemoteDriveRegistry()
        registry.setProviders([owner], for: RemoteDriveGroup("tests.owner"))
        let c = coordinator(dir)
        c.drives = registry
        c.systemProxyApplies = { _ in true }
        do { try await c.open(.init(source: .url(origin.appendingPathComponent("stable/a.wav")), autoplay: false, enginePreference: .avfoundation)); Issue.record("must be refused") }
        catch let error as FlayerError { #expect(error.category == .permissionDenied && error.recoveries == [.switchEngine(.mpv)]) }
        #expect(server.requests.isEmpty, "the credential was never sent")
        c.library.close()
        await c.shutdown()
    }
}

@Suite("Drive proxy policy")
struct DriveProxyPolicyTests {
    @Test func credentialsOverPlainHttpAreNeverProxied() {
        let table: [(String, Bool, Bool)] = [
            ("http://127.0.0.1:8686/a.mkv", true, false), ("http://192.168.1.9:5244/a", true, false), ("http://10.0.0.5/a", true, false),
            ("http://nas.local:5244/a", true, false), ("http://HOST.example.com/a", true, false),
            ("https://dav.pikpak.ai/a", true, true), ("https://alist.example.com:5244/dav/a", true, true),
            ("http://127.0.0.1:8686/a.mkv", false, true), ("http://example.org/a", false, true), ("https://example.org/a", false, true),
        ]
        for (text, carries, allowed) in table {
            #expect(RemoteDriveProxyPolicy.mayUseProxy(to: URL(string: text)!, carriesAuthorization: carries) == allowed, "\(text) \(carries)")
        }
    }

    @Test func theClientAppliesThePredicatePerRequest() {
        let proxy = URL(string: "http://proxy.example.com:3128")
        func dictionary(_ url: String, authorization: Bool) -> [String: Any]? {
            var request = URLRequest(url: URL(string: url)!)
            if authorization { request.setValue("Basic x", forHTTPHeaderField: "Authorization") }
            let configuration = URLSessionConfiguration.ephemeral
            WebDAVClient.applyProxy(proxy, to: configuration, for: request)
            return configuration.connectionProxyDictionary as? [String: Any]
        }
        #expect(dictionary("http://192.168.1.9:5244/dav", authorization: true)?.isEmpty == true, "an empty dictionary: no proxy, not even the system's")
        #expect(dictionary("http://127.0.0.1:8686/", authorization: true)?.isEmpty == true)
        #expect(dictionary("http://nas.local/dav", authorization: true)?.isEmpty == true)
        #expect(dictionary("https://dav.pikpak.ai/", authorization: true)?["HTTPSProxy"] as? String == "proxy.example.com")
        #expect(dictionary("http://192.168.1.9:5244/dav", authorization: false)?["HTTPProxy"] as? String == "proxy.example.com")
        #expect(dictionary("https://cdn.example.net/a?sign=x", authorization: false)?["HTTPSPort"] as? Int == 3128)
    }
}
