import Foundation
import Testing
@testable import Flayer

/// Keeps tokens in memory only.
final class MemoryMediaServerTokenStore: MediaServerTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    init(_ values: [String: String] = [:]) { self.values = values }
    func token(for account: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func setToken(_ token: String?, for account: String) throws { lock.lock(); values[account] = token; lock.unlock() }
    var all: [String: String] { lock.lock(); defer { lock.unlock() }; return values }
}

/// A Keychain that reads but refuses to delete (an access control list that no longer matches the app).
final class UndeletableMediaServerTokenStore: MediaServerTokenStoring, @unchecked Sendable {
    private let stored: String
    init(_ stored: String) { self.stored = stored }
    func token(for account: String) throws -> String? { stored }
    func setToken(_ token: String?, for account: String) throws { throw CocoaError(.fileWriteNoPermission) }
}

/// A latch a test opens when it has seen what it needs; the server's answers wait on it instead of
/// on a fixed delay, so a stalled test process cannot let the answer arrive before the test looks.
final class FileGate: @unchecked Sendable {
    static let limit: TimeInterval = 60
    private let condition = NSCondition()
    private var isOpen = false
    func open() { condition.lock(); isOpen = true; condition.broadcast(); condition.unlock() }
    func wait() {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(Self.limit)
        while !isOpen, condition.wait(until: deadline) {}
    }
}

/// A scripted Jellyfin or Emby on a loopback server. Every route except the public
/// info and sign-in answers 401 unless the request carries the fake token in the
/// header the server kind expects. The fixture credentials are obviously fake.
final class MockMediaServer: @unchecked Sendable {
    static let token = "FAKE-TOKEN-flayer-tests-0123456789"
    static let password = "fake-password-flayer-tests"
    static let userName = "tester"
    static let deviceID = "00000000-0000-4000-8000-00000000f1a7"

    let kind: MediaServerKind
    let server: LoopbackHTTPServer
    private let lock = NSLock()
    private var state = Settings()

    struct Settings {
        var legacyRoutesOnly = false
        var embyPrefixOnly = false
        var mediaSources: [[String: Any]] = MockMediaServer.directSources()
        var files: [String: Data] = [:]
        var redirectItemsTo: URL?
        /// The poster of item01; the default four bytes are no decodable image.
        var image = Data([0x89, 0x50, 0x4E, 0x47])
        /// Holds the poster answer back (the route queue is serial, so everything waits).
        var imageDelay: TimeInterval = 0
        /// Holds the answers from `files` (streams, subtitles) back the same way.
        var fileDelay: TimeInterval = 0
        /// Holds the answers from `files` back until the test opens the gate (at most `FileGate.limit` seconds).
        var fileGate: FileGate?
    }

    init(kind: MediaServerKind) throws {
        self.kind = kind
        let box = RouteBox()
        server = try LoopbackHTTPServer { request in box.handler?(request) ?? .notFound }
        // A queued listener callback may outlive the fixture that owns it.
        box.handler = { [weak self] in self?.route($0) ?? .notFound }
    }

    private final class RouteBox: @unchecked Sendable { var handler: ((LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response)? }

    func start() async throws -> URL { try await server.start() }
    func configure(_ change: (inout Settings) -> Void) { lock.lock(); change(&state); lock.unlock() }
    var settings: Settings { lock.lock(); defer { lock.unlock() }; return state }
    var requests: [LoopbackHTTPServer.Request] { server.requests }

    func account(base: URL) -> MediaServerAccount {
        MediaServerAccount(kind: kind, name: "Mock", baseURL: base, userName: Self.userName, userID: "user01", serverID: "server01")
    }

    func client(base: URL, token: String? = MockMediaServer.token, maximumSubtitleBytes: Int = MediaServerClient.subtitleLimit) -> (MediaServerClient, MemoryMediaServerTokenStore) {
        let account = account(base: base)
        let store = MemoryMediaServerTokenStore(token.map { [account.keychainAccount: $0] } ?? [:])
        return (MediaServerClient(account: account, tokens: store, deviceID: Self.deviceID, timeout: 10, maximumSubtitleBytes: maximumSubtitleBytes), store)
    }

    func isAuthorized(_ request: LoopbackHTTPServer.Request) -> Bool {
        switch kind {
        case .jellyfin: return request.header("authorization")?.contains("Token=\"\(Self.token)\"") == true
        case .emby: return request.header("x-emby-token") == Self.token
        }
    }

    static func directSources(container: String = "mp4", subtitles: [[String: Any]] = []) -> [[String: Any]] {
        [["Id": "ms01", "Container": container, "Protocol": "File", "IsRemote": false, "Path": "/srv/media/Movie.mp4",
          "SupportsDirectPlay": true, "SupportsDirectStream": true,
          "MediaStreams": [["Type": "Video", "Index": 0, "Codec": "hevc"], ["Type": "Audio", "Index": 1, "Codec": "eac3"]] + subtitles]]
    }

    static let views: [[String: Any]] = [["Id": "lib01", "Name": "电影", "Type": "CollectionFolder", "IsFolder": true, "CollectionType": "movies"]]
    static let libraryItems: [[String: Any]] = [
        ["Id": "item01", "Name": "Movie 1", "Type": "Movie", "IsFolder": false, "RunTimeTicks": 50_000_000, "ProductionYear": 2024,
         "ImageTags": ["Primary": "tag01"], "UserData": ["PlaybackPositionTicks": 20_000_000, "Played": false]],
        ["Id": "show01", "Name": "Show", "Type": "Series", "IsFolder": true],
        ["Id": "item03", "Name": "Pilot", "Type": "Episode", "IsFolder": false, "SeriesName": "Show", "ParentIndexNumber": 1, "IndexNumber": 2],
    ]

    private func route(_ request: LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response {
        let settings = self.settings
        var path = request.path
        if settings.embyPrefixOnly {
            guard path.hasPrefix("/emby/") else { return .notFound }
            path.removeFirst(5)
        }
        if path == "/System/Info/Public", request.method == "GET" {
            var info: [String: Any] = ["ServerName": "Mock \(kind.displayName)", "Id": "server01", "Version": "10.10.7"]
            if kind == .jellyfin { info["ProductName"] = "Jellyfin Server" }
            return .json(info)
        }
        if path == "/Users/AuthenticateByName", request.method == "POST" {
            let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: String]
            guard body == ["Username": Self.userName, "Pw": Self.password] else { return .unauthorized }
            return .json(["User": ["Id": "user01", "Name": Self.userName, "ServerId": "server01"], "AccessToken": Self.token, "ServerId": "server01"])
        }
        guard isAuthorized(request) else { return .unauthorized }
        switch (request.method, path) {
        case ("GET", "/UserViews"), ("GET", "/UserItems/Resume"), ("GET", "/Items"):
            if settings.legacyRoutesOnly || kind == .emby { return .notFound }
            if path == "/Items", let target = settings.redirectItemsTo { return .redirect(target.absoluteString) }
            return listing(path, request)
        case ("GET", "/Users/user01/Views"), ("GET", "/Users/user01/Items/Resume"), ("GET", "/Users/user01/Items"):
            return listing(path, request)
        case ("POST", let p) where p.hasSuffix("/PlaybackInfo"):
            return .json(["PlaySessionId": "ps01", "MediaSources": settings.mediaSources])
        case ("POST", "/Sessions/Playing"), ("POST", "/Sessions/Playing/Progress"), ("POST", "/Sessions/Playing/Stopped"), ("POST", "/Sessions/Logout"):
            return .init(status: 204)
        case ("GET", "/Items/item01/Images/Primary"):
            if settings.imageDelay > 0 { Thread.sleep(forTimeInterval: settings.imageDelay) }
            return .init(headers: ["Content-Type": "image/png"], body: settings.image)
        default:
            if let data = settings.files[path] {
                if settings.fileDelay > 0 { Thread.sleep(forTimeInterval: settings.fileDelay) }
                settings.fileGate?.wait()
                return .init(headers: ["Content-Type": "application/octet-stream"], body: data)
            }
            return .notFound
        }
    }

    private func listing(_ path: String, _ request: LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response {
        if path.hasSuffix("Views") { return .json(["Items": Self.views, "TotalRecordCount": Self.views.count]) }
        if path.hasSuffix("/Resume") { return .json(["Items": [Self.libraryItems[0]], "TotalRecordCount": 1]) }
        let start = Int(request.query["startIndex"] ?? "") ?? 0, limit = Int(request.query["limit"] ?? "") ?? 100
        let slice = Array(Self.libraryItems.dropFirst(start).prefix(limit))
        return .json(["Items": slice, "TotalRecordCount": Self.libraryItems.count, "StartIndex": start])
    }

    /// No request target ever carries the token or an api_key parameter.
    func expectNoSecretInURLs() {
        for request in requests {
            #expect(!request.target.contains(Self.token))
            #expect(!request.target.lowercased().contains("api_key"))
            #expect(!request.target.contains(Self.password))
        }
    }
}

@Suite("Jellyfin and Emby client", .serialized)
struct MediaServerClientTests {
    @Test func releasedMockIgnoresALateRequestWithoutRetainingTheFixture() async throws {
        var owner: MockMediaServer? = try MockMediaServer(kind: .jellyfin)
        let isReleased = { [weak owner] in owner == nil }
        let server = try #require(owner?.server)
        let base = try await server.start()
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = base.appendingPathComponent("System/Info/Public")
        let (_, active) = try await session.data(from: url)
        #expect((active as? HTTPURLResponse)?.statusCode == 200)

        // Keep only the listener, mirroring an already enqueued receive after teardown.
        owner = nil
        try #require(isReleased())
        let (_, late) = try await session.data(from: url)
        #expect((late as? HTTPURLResponse)?.statusCode == 404)
        #expect(server.requests.count == 2)
    }

    private static func text(_ value: Any) -> String {
        var dumped = ""
        dump(value, to: &dumped)
        return String(describing: value) + String(reflecting: value) + dumped
    }

    @Test func coreIOMultipleVersionsPreferAnActuallyPlayableOriginalAndItsSubtitle() async throws {
        let a = MediaServerAccount(kind: .jellyfin, name: "fixture", baseURL: URL(string: "https://fixture.invalid/")!,
                                   userName: "tester", userID: "u", serverID: "srv")
        let client = MediaServerClient(account: a, tokens: MemoryMediaServerTokenStore(), deviceID: "test")
        let bad: [String: Any] = ["Id": "unusable"]
        let tc: [String: Any] = ["Id": "tc", "TranscodingUrl": "/Videos/x/master.m3u8"]
        let good: [String: Any] = ["Id": "playable", "SupportsDirectPlay": true, "Container": "mkv",
            "MediaStreams": [["Type": "Subtitle", "Index": 3, "Codec": "srt", "IsExternal": true]]]
        func plan(_ versions: [[String: Any]]) async throws -> MediaServerPlaybackPlan {
            let data = try JSONSerialization.data(withJSONObject: ["MediaSources": versions, "PlaySessionId": "s"])
            return try await client.plan(item: MediaServerItemRef(id: "x", title: "fixture"),
                                   info: JSONDecoder().decode(MediaServerPlaybackInfo.self, from: data), token: "fake")
        }
        let chosen = try await plan([bad, tc, good])
        #expect(chosen.mediaSourceID == "playable" && chosen.playSessionID == "s")
        #expect(chosen.method == .directPlay && chosen.subtitles.map(\.index) == [3])
        #expect(try await plan([bad, tc]).method == .transcode)
        await #expect(throws: FlayerError.self) { try await plan([bad]) }
    }

    @Test func probeTellsJellyfinFromEmbyAndFindsTheEmbyPrefix() async throws {
        let jellyfin = try MockMediaServer(kind: .jellyfin)
        let jellyfinBase = try await jellyfin.start()
        let found = try await MediaServerClient.probe(jellyfinBase)
        #expect(found.kind == .jellyfin && found.baseURL == jellyfinBase && found.serverID == "server01")

        let emby = try MockMediaServer(kind: .emby)
        emby.configure { $0.embyPrefixOnly = true }
        let embyBase = try await emby.start()
        let prefixed = try await MediaServerClient.probe(embyBase)
        #expect(prefixed.kind == .emby)
        #expect(prefixed.baseURL.path == "/emby")
        #expect(emby.requests.map(\.path) == ["/System/Info/Public", "/emby/System/Info/Public"])
        jellyfin.server.stop(); emby.server.stop()
    }

    @Test func signInSendsTheExactHeadersAndBodyAndKeepsTheTokenOutOfTheAccount() async throws {
        for kind in MediaServerKind.allCases {
            let mock = try MockMediaServer(kind: kind)
            let base = try await mock.start()
            let store = MemoryMediaServerTokenStore()
            let pending = MediaServerAccount(kind: kind, name: "Mock", baseURL: base, userName: MockMediaServer.userName, serverID: "server01")
            let client = MediaServerClient(account: pending, tokens: store, deviceID: MockMediaServer.deviceID, timeout: 10)
            let account = try await client.authenticate(userName: MockMediaServer.userName, password: MockMediaServer.password)
            #expect(account.userID == "user01" && account.serverID == "server01" && account.keychainAccount == "server01/user01")
            #expect(store.all == ["server01/user01": MockMediaServer.token])

            let request = try #require(mock.requests.first { $0.path == "/Users/AuthenticateByName" })
            let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: String])
            #expect(body == ["Username": MockMediaServer.userName, "Pw": MockMediaServer.password])
            let identity = "Client=\"Flayer\", Device=\"Mac\", DeviceId=\"\(MockMediaServer.deviceID)\", Version=\"\(MediaServerClient.clientVersion)\""
            switch kind {
            case .jellyfin:
                #expect(request.header("authorization") == "MediaBrowser " + identity)
                #expect(request.header("x-emby-authorization") == nil)
            case .emby:
                #expect(request.header("x-emby-authorization") == "Emby " + identity)
                #expect(request.header("authorization") == nil && request.header("x-emby-token") == nil)
            }

            // Signed in: the token rides in the header the server kind expects.
            let signedIn = MediaServerClient(account: account, tokens: store, deviceID: MockMediaServer.deviceID, timeout: 10)
            _ = try await signedIn.views()
            let browse = try #require(mock.requests.last)
            switch kind {
            case .jellyfin: #expect(browse.header("authorization") == "MediaBrowser " + identity + ", Token=\"\(MockMediaServer.token)\"")
            case .emby:
                #expect(browse.header("x-emby-token") == MockMediaServer.token)
                #expect(browse.header("x-emby-authorization") == "Emby UserId=\"user01\", " + identity)
            }

            for value in [Self.text(account), Self.text(client), Self.text(signedIn)] {
                #expect(!value.contains(MockMediaServer.token) && !value.contains(MockMediaServer.password))
            }
            let stored = String(decoding: try JSONEncoder().encode(account), as: UTF8.self)
            #expect(!stored.contains(MockMediaServer.token) && !stored.contains(MockMediaServer.password))
            mock.expectNoSecretInURLs()
            mock.server.stop()
        }
    }

    @Test func wrongPasswordAndExpiredTokenAreReportedAsPermissionProblems() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        let store = MemoryMediaServerTokenStore()
        let pending = MediaServerAccount(kind: .jellyfin, name: "Mock", baseURL: base, userName: MockMediaServer.userName)
        do {
            _ = try await MediaServerClient(account: pending, tokens: store, deviceID: MockMediaServer.deviceID).authenticate(userName: "tester", password: "wrong-fake")
            Issue.record("A wrong password must not sign in")
        } catch let error as FlayerError {
            #expect(error.category == .permissionDenied && error.message == "用户名或密码不正确")
        }
        #expect(store.all.isEmpty)

        let (client, _) = mock.client(base: base, token: "FAKE-EXPIRED-TOKEN")
        do {
            _ = try await client.views()
            Issue.record("An expired token must fail")
        } catch let error as FlayerError {
            #expect(error.category == .permissionDenied)
            #expect(error.recoveries == [.openSettings(.network)])
            #expect(!Self.text(error).contains("FAKE-EXPIRED-TOKEN") && !Self.text(error).contains("127.0.0.1"))
        }
        let (missing, _) = mock.client(base: base, token: nil)
        await #expect(throws: FlayerError.self) { _ = try await missing.views() }
        mock.server.stop()
    }

    @Test func browsingUsesCurrentRoutesPagesAndFallsBackToLegacyRoutes() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        let (client, _) = mock.client(base: base)
        #expect(try await client.views().map(\.id) == ["lib01"])
        let first = try await client.items(parentID: "lib01", start: 0, limit: 2)
        #expect(first.items.map(\.id) == ["item01", "show01"] && first.totalRecordCount == 3)
        let second = try await client.items(parentID: "lib01", start: 2, limit: 2)
        #expect(second.items.map(\.id) == ["item03"] && second.startIndex == 2)
        #expect(second.items[0].displayTitle == "Show S01E02 · Pilot")
        let resume = try await client.resumeItems()
        #expect(resume.first?.resumeSeconds == 2 && resume.first?.runTimeSeconds == 5 && resume.first?.primaryImageTag == "tag01")
        #expect(try await client.image(itemID: "item01", tag: "tag01").count == 4)
        let modern = mock.requests.map(\.path)
        #expect(modern.contains("/UserViews") && modern.contains("/Items") && modern.contains("/UserItems/Resume"))
        #expect(mock.requests.first { $0.path == "/Items" }?.query["userId"] == "user01")
        #expect(mock.requests.first { $0.path == "/Items" }?.query["parentId"] == "lib01")

        mock.server.clearRequests()
        mock.configure { $0.legacyRoutesOnly = true }
        #expect(try await client.views().map(\.id) == ["lib01"])
        #expect(try await client.items(parentID: "lib01").items.count == 3)
        #expect(mock.requests.map(\.path) == ["/UserViews", "/Users/user01/Views", "/Items", "/Users/user01/Items"])
        mock.expectNoSecretInURLs()
        mock.server.stop()

        let emby = try MockMediaServer(kind: .emby)
        let embyBase = try await emby.start()
        let (embyClient, _) = emby.client(base: embyBase)
        #expect(try await embyClient.views().count == 1)
        #expect(try await embyClient.items(parentID: "lib01").items.count == 3)
        #expect(emby.requests.map(\.path) == ["/Users/user01/Views", "/Users/user01/Items"])
        emby.server.stop()
    }

    @Test func playbackInfoAsksForTheOriginalFileAndBuildsADirectStreamURL() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        mock.configure { $0.mediaSources = MockMediaServer.directSources(container: "matroska,webm") }
        let (client, _) = mock.client(base: base)
        let plan = try await client.playbackPlan(for: .init(id: "item01", title: "Movie 1", startSeconds: 2))

        let request = try #require(mock.requests.first { $0.path == "/Items/item01/PlaybackInfo" })
        #expect(request.method == "POST" && request.query["userId"] == "user01")
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        #expect(body["MaxStreamingBitrate"] as? Int == 1_000_000_000)
        #expect(body["EnableDirectPlay"] as? Bool == true && body["EnableDirectStream"] as? Bool == true)
        let profile = try #require(body["DeviceProfile"] as? [String: Any])
        #expect(profile["MaxStreamingBitrate"] as? Int == 1_000_000_000)
        #expect((profile["CodecProfiles"] as? [Any])?.isEmpty == true && (profile["ContainerProfiles"] as? [Any])?.isEmpty == true)
        let direct = try #require(profile["DirectPlayProfiles"] as? [[String: Any]])
        let video = try #require(direct.first { $0["Type"] as? String == "Video" })
        let codecs = Set(((video["VideoCodec"] as? String) ?? "").split(separator: ",").map(String.init))
        #expect(codecs.isSuperset(of: ["hevc", "av1", "vp9", "h264"]))
        #expect(((video["Container"] as? String) ?? "").contains("mkv"))
        let subtitles = try #require(profile["SubtitleProfiles"] as? [[String: String]])
        #expect(subtitles.contains(["Format": "srt", "Method": "External"]) && subtitles.contains(["Format": "ass", "Method": "External"]))
        #expect(subtitles.contains(["Format": "pgssub", "Method": "Embed"]))
        #expect(!subtitles.contains { $0["Method"] == "Encode" })

        #expect(plan.method == .directPlay && plan.mediaSourceID == "ms01" && plan.playSessionID == "ps01" && plan.startSeconds == 2)
        #expect(plan.streamURL.path == "/Videos/item01/stream.mkv")
        let query = URLComponents(url: plan.streamURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.map(\.name) == ["static", "mediaSourceId", "playSessionId", "deviceId"])
        #expect(query.first { $0.name == "deviceId" }?.value == MockMediaServer.deviceID)
        #expect(!NativeLiveResolver.shouldResolveWebpage(plan.streamURL))
        #expect(!plan.streamURL.absoluteString.contains(MockMediaServer.token))
        #expect(plan.headers["Authorization"]?.contains("Token=\"\(MockMediaServer.token)\"") == true)
        #expect(!Self.text(plan).contains(MockMediaServer.token) && !Self.text(plan).contains(plan.streamURL.absoluteString))
        mock.expectNoSecretInURLs()
        mock.server.stop()

        let emby = try MockMediaServer(kind: .emby)
        let embyBase = try await emby.start()
        let (embyClient, _) = emby.client(base: embyBase)
        let embyPlan = try await embyClient.playbackPlan(for: .init(id: "item01", title: "Movie 1"))
        #expect(embyPlan.headers == ["X-Emby-Token": MockMediaServer.token])
        #expect(embyPlan.streamURL.path == "/Videos/item01/stream.mp4")
        #expect(emby.requests.first { $0.path.hasSuffix("/PlaybackInfo") }?.query["UserId"] == "user01")
        emby.server.stop()
    }

    @Test func transcodingURLsLoseTheirTokensAndRemoteSourcesGetNoHeaders() async throws {
        let raw = URL(string: "http://nas.invalid:8096/videos/item01/master.m3u8?MediaSourceId=ms01&api_key=SECRET1&ApiKey=SECRET2&X-Emby-Token=SECRET3&token=SECRET4&VideoCodec=hevc")!
        let clean = try #require(MediaServerClient.sanitizedStreamURL(raw))
        #expect(!clean.absoluteString.contains("SECRET"))
        #expect(clean.absoluteString == "http://nas.invalid:8096/videos/item01/master.m3u8?MediaSourceId=ms01&VideoCodec=hevc")

        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        let (client, _) = mock.client(base: base)
        mock.configure {
            $0.mediaSources = [["Id": "ms01", "Container": "mkv", "Protocol": "File", "SupportsDirectPlay": false, "SupportsDirectStream": false,
                                "TranscodingUrl": "/videos/item01/master.m3u8?MediaSourceId=ms01&api_key=SECRET-NOT-REAL&VideoCodec=hevc"]]
        }
        let transcode = try await client.playbackPlan(for: .init(id: "item01", title: "Movie 1"))
        #expect(transcode.method == .transcode)
        #expect(transcode.streamURL.absoluteString == base.absoluteString + "/videos/item01/master.m3u8?MediaSourceId=ms01&VideoCodec=hevc")
        #expect(transcode.headers["Authorization"]?.contains(MockMediaServer.token) == true)

        mock.configure {
            $0.mediaSources = [["Id": "ms01", "Container": "mkv", "Protocol": "Http", "IsRemote": true, "Path": "https://cdn.invalid/movie.mkv",
                                "SupportsDirectPlay": true, "SupportsDirectStream": true]]
        }
        let remote = try await client.playbackPlan(for: .init(id: "item01", title: "Movie 1"))
        #expect(remote.streamURL.absoluteString == "https://cdn.invalid/movie.mkv" && remote.headers.isEmpty)

        mock.configure { $0.mediaSources = [] }
        await #expect(throws: FlayerError.self) { _ = try await client.playbackPlan(for: .init(id: "item01", title: "x")) }
        await #expect(throws: FlayerError.self) { _ = try await client.playbackPlan(for: .init(id: "../etc", title: "x")) }
        mock.expectNoSecretInURLs()
        mock.server.stop()
    }

    @Test func aCrossOriginRedirectIsRefusedAndTheOtherHostSeesNothing() async throws {
        let other = try LoopbackHTTPServer { _ in .json(["Items": []]) }
        let otherBase = try await other.start()
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        mock.configure { $0.redirectItemsTo = otherBase.appendingPathComponent("Items") }
        let (client, _) = mock.client(base: base)
        do {
            _ = try await client.items(parentID: "lib01")
            Issue.record("A redirect to another origin must fail")
        } catch let error as FlayerError {
            #expect(error.category == .network)
        }
        #expect(other.requests.isEmpty)
        other.stop(); mock.server.stop()
    }

    @Test func subtitlesArePrivateFilesImageFormatsAreSkippedAndTheCapHolds() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        let srt = Data("1\n00:00:00,000 --> 00:00:02,000\n你好\n".utf8)
        mock.configure {
            $0.mediaSources = MockMediaServer.directSources(subtitles: [
                ["Type": "Subtitle", "Index": 2, "Codec": "subrip", "Language": "chi", "IsExternal": true, "DeliveryMethod": "External"],
                ["Type": "Subtitle", "Index": 3, "Codec": "PGSSUB", "Language": "eng", "IsExternal": true, "DeliveryMethod": "External"],
                ["Type": "Subtitle", "Index": 4, "Codec": "ass", "Language": "eng", "IsExternal": false, "DeliveryMethod": "External"],
                ["Type": "Subtitle", "Index": 5, "Codec": "subrip", "Language": "jpn", "IsExternal": false, "DeliveryMethod": "Embed"],
            ])
            $0.files["/Videos/item01/ms01/Subtitles/2/Stream.srt"] = srt
            $0.files["/Videos/item01/ms01/Subtitles/4/Stream.ass"] = Data(repeating: 0x41, count: 4096)
        }
        let (client, _) = mock.client(base: base, maximumSubtitleBytes: 1024)
        let plan = try await client.playbackPlan(for: .init(id: "item01", title: "Movie 1"))
        #expect(plan.subtitles.map(\.index) == [2, 4])
        let directory = try MediaServerClient.makeSubtitleDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try await client.downloadSubtitles(plan, into: directory)
        #expect(files.map(\.lastPathComponent) == ["01.chi.srt"])
        #expect(MediaServerClient.subtitleLanguage(of: files[0]) == "chi")
        #expect(MediaServerClient.subtitleLanguage(of: directory.appendingPathComponent("02.srt")) == nil)
        #expect(try Data(contentsOf: files[0]) == srt)
        let folderMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700 && fileMode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["01.chi.srt"])
        #expect(!mock.requests.contains { $0.path.contains("/Subtitles/3/") || $0.path.contains("/Subtitles/5/") })
        #expect(mock.requests.filter { $0.path.contains("/Subtitles/") }.allSatisfy(mock.isAuthorized))
        mock.expectNoSecretInURLs()
        mock.server.stop()
    }

    @Test func progressReportsUseTicksAndLogoutDeletesTheToken() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        let (client, store) = mock.client(base: base)
        let plan = try await client.playbackPlan(for: .init(id: "item01", title: "Movie 1"))
        try await client.report(.start, plan: plan, position: 0, paused: false)
        try await client.report(.progress, plan: plan, position: 12.5, paused: true)
        try await client.report(.stopped, plan: plan, position: 42, paused: true)
        let reports = mock.requests.filter { $0.path.hasPrefix("/Sessions/Playing") }
        #expect(reports.map(\.path) == ["/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"])
        let bodies = reports.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
        #expect(bodies.map { $0["PositionTicks"] as? Int } == [0, 125_000_000, 420_000_000])
        #expect(bodies.allSatisfy { $0["ItemId"] as? String == "item01" && $0["MediaSourceId"] as? String == "ms01" && $0["PlaySessionId"] as? String == "ps01" })
        #expect(bodies[1]["IsPaused"] as? Bool == true && bodies[0]["PlayMethod"] as? String == "DirectPlay")

        try await client.logout()
        #expect(store.all.values.isEmpty)
        let logout = try #require(mock.requests.last)
        #expect(logout.path == "/Sessions/Logout" && mock.isAuthorized(logout))
        await #expect(throws: FlayerError.self) { _ = try await client.views() }
        mock.expectNoSecretInURLs()
        mock.server.stop()
    }

    @Test func logoutDeletesTheTokenBeforeTheServerAnswers() async throws {
        // A server that is slow to answer: quitting meanwhile must not leave the token behind.
        let slow = try LoopbackHTTPServer { _ in Thread.sleep(forTimeInterval: 2); return .init(status: 204) }
        let base = try await slow.start()
        let account = MediaServerAccount(kind: .jellyfin, name: "Slow", baseURL: base, userName: MockMediaServer.userName,
                                         userID: "user01", serverID: "server01")
        let store = MemoryMediaServerTokenStore([account.keychainAccount: MockMediaServer.token])
        let client = MediaServerClient(account: account, tokens: store, deviceID: MockMediaServer.deviceID, timeout: 10)
        let logout = Task { try await client.logout() }
        var waited = 0
        while !slow.requests.contains(where: { $0.path == "/Sessions/Logout" }), waited < 250 {
            try await Task.sleep(nanoseconds: 20_000_000); waited += 1
        }
        let request = try #require(slow.requests.first { $0.path == "/Sessions/Logout" })
        #expect(store.all.isEmpty, "The Keychain item goes before the request is sent")
        #expect(request.header("authorization")?.contains("Token=\"\(MockMediaServer.token)\"") == true)
        logout.cancel()
        _ = try? await logout.value
        slow.stop()
    }

    @Test func logoutEndsTheServerSessionEvenWhenTheKeychainDeleteFails() async throws {
        // The account is already gone from the app, so the token must at least stop working on the server.
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let client = MediaServerClient(account: mock.account(base: base), tokens: UndeletableMediaServerTokenStore(MockMediaServer.token),
                                       deviceID: MockMediaServer.deviceID, timeout: 10)
        do {
            try await client.logout()
            Issue.record("A failed Keychain delete must be reported")
        } catch let error as FlayerError {
            #expect(error.message == "无法从钥匙串删除登录凭据")
        }
        let logout = try #require(mock.requests.first { $0.path == "/Sessions/Logout" })
        #expect(mock.isAuthorized(logout))
        mock.expectNoSecretInURLs()
    }

    @MainActor @Test func importAndResetForgetTheTokensOfServersTheyDrop() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        let kept = mock.account(base: base)
        let dropped = MediaServerAccount(kind: .jellyfin, name: "Old", baseURL: base, userName: "old", userID: "user02", serverID: "server01")
        let store = MemoryMediaServerTokenStore([kept.keychainAccount: "FAKE-KEPT-TOKEN", dropped.keychainAccount: MockMediaServer.token])
        let result = FlayerPreferencesStore.reconcileMediaServerTokens(old: [kept, dropped, dropped], new: [kept], tokens: store,
                                                                       deviceID: MockMediaServer.deviceID)
        // Deleted at once, before the server hears anything.
        #expect(store.all == [kept.keychainAccount: "FAKE-KEPT-TOKEN"])
        await result.ending?.value
        let logouts = mock.requests.filter { $0.path == "/Sessions/Logout" }
        #expect(logouts.count == 1 && logouts.allSatisfy(mock.isAuthorized), "The dropped server's session ends with its own token")
        #expect(FlayerPreferencesStore.reconcileMediaServerTokens(old: [kept], new: [kept], tokens: store, deviceID: MockMediaServer.deviceID).ending == nil)
        #expect(store.all == [kept.keychainAccount: "FAKE-KEPT-TOKEN"])
        mock.expectNoSecretInURLs()
        mock.server.stop()
    }

    @Test func serverAddressesAreValidatedAndCarryNoCredentials() throws {
        #expect(try MediaServerAccount.validatedBaseURL("nas.local:8096/").absoluteString == "http://nas.local:8096")
        #expect(try MediaServerAccount.validatedBaseURL("https://media.example/jellyfin/").absoluteString == "https://media.example/jellyfin")
        for bad in ["ftp://nas.local", "http://user:pass@nas.local", "http://nas.local/?api_key=x", "http://nas.local/#x", "http://"] {
            #expect(throws: FlayerError.self) { _ = try MediaServerAccount.validatedBaseURL(bad) }
        }
        #expect(MediaServerClient.streamExtension("mov,mp4,m4a,3gp,3g2,mj2") == "mp4")
        #expect(MediaServerClient.streamExtension("mpegts") == "ts" && MediaServerClient.streamExtension(nil) == "mkv")
        #expect(MediaServerClient.isUsableToken(MockMediaServer.token) && !MediaServerClient.isUsableToken("a\"b") && !MediaServerClient.isUsableToken(""))
    }
}
