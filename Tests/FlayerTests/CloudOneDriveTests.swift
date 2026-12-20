import Foundation
import Testing
@testable import Flayer

@Suite("Cloud OneDrive provider", .serialized)
struct CloudOneDriveTests {
    private struct Tokens: CloudAccessTokenProviding {
        func accessToken() async throws -> String { "onedrive-access-fixture" }
        func accessToken(replacing rejected: String) async throws -> String { "onedrive-access-replacement-fixture" }
    }

    private let accountKey = CloudRandom.accountKey()

    private func provider(_ server: CloudStubServer, needsSignIn: @escaping @Sendable () -> Bool = { false },
                          signInAgain: @escaping @Sendable () async throws -> Void = {},
                          notice: @escaping @Sendable (String) -> Void = { _ in },
                          downloadDirectory: @escaping @Sendable () -> URL = { FileManager.default.temporaryDirectory })
        -> CloudOneDriveProvider {
        CloudOneDriveProvider(accountKey: accountKey, displayName: CloudService.oneDrive.productName,
                              client: CloudHTTPClient(service: .oneDrive, tokens: Tokens()),
                              apiBase: URL(string: server.address + "/v1.0")!, signInAgain: signInAgain,
                              needsSignIn: needsSignIn, notice: notice, downloadDirectory: downloadDirectory)
    }

    private func source(_ id: String = "film", name: String = "雾港的回声.mkv") -> MediaSource {
        let address = CloudDriveAddress(service: .oneDrive, accountKey: accountKey)
        let entry = NetworkShareEntry(url: address.url(itemID: id, name: name), name: name, kind: .media,
                                      size: nil, modified: nil, itemID: id)
        return address.stableSource(for: entry)
    }

    @Test func readsTheDriveIDAndOwnerAtSignIn() async throws {
        let server = try await CloudStubServer.start { _, _ in
            .json(#"{"id":"drive-fixture","owner":{"user":{"displayName":"雾港的回声"}}}"#)
        }
        defer { server.stop() }
        let identity = try await CloudOneDriveProvider.identity(
            client: CloudHTTPClient(service: .oneDrive, tokens: Tokens()), apiBase: URL(string: server.address + "/v1.0")!)
        #expect(identity.accountID == "drive-fixture")
        #expect(identity.displayName == "雾港的回声")
        let request = try #require(server.requests.first)
        #expect(request.method == "GET" && request.path == "/v1.0/me/drive")
        #expect(request.headers["authorization"] == "Bearer onedrive-access-fixture")
        #expect(request.query.isEmpty)
    }

    @Test func listsRootAndChildFoldersAndFollowsAllPages() async throws {
        let server = try await CloudStubServer.start { request, _ in
            if request.path.hasSuffix("/folder/children") {
                return .json(#"{"value":[{"id":"nested","name":"星环战记 第1集.mkv","file":{}}]}"#)
            }
            if request.query["$skipToken"] == "fixture-next" {
                return .json(#"{"value":[{"id":"audio","name":"晴空物语.flac","file":{}},{"id":"cue","name":"时轨之门.cue","file":{}},{"id":"film","name":"雾港的回声.mkv","file":{}}]}"#)
            }
            return .json("""
                {"value":[
                    {"id":"folder","name":"星环战记","folder":{}},
                    {"id":"film","name":"雾港的回声.mkv","size":4096,"eTag":"etag-fixture","file":{"mimeType":"video/x-matroska"}},
                    {"id":"sub","name":"雾港的回声.ass","file":{"mimeType":"text/plain"}},
                    {"id":"image","name":"晴空物语.png","file":{"mimeType":"image/png"}},
                    {"id":"doc","name":"时轨之门.txt","file":{"mimeType":"text/plain"}}],
                 "@odata.nextLink":"/v1.0/me/drive/root/children?$skipToken=fixture-next"}
                """)
        }
        defer { server.stop() }
        let drive = provider(server)
        let entries = try await drive.list(drive.rootFolder)
        #expect(Set(entries.compactMap(\.itemID)) == Set(["folder", "film", "sub", "audio"]))
        #expect(entries.first?.kind == .folder)
        #expect(entries.filter { $0.kind == .media }.count == 2)
        #expect(entries.filter { $0.kind == .subtitle }.map(\.itemID) == ["sub"])
        #expect(entries.filter { $0.itemID == "film" }.map(\.etag) == ["etag-fixture"])
        #expect(entries.allSatisfy { $0.url.host == accountKey && $0.url.scheme == "flayer-onedrive" && $0.url.query == nil })
        let folder = try #require(entries.first)
        let nested = try await drive.list(RemoteDriveFolder(url: folder.url, itemID: folder.itemID))
        #expect(nested.map(\.itemID) == ["nested"])
        #expect(server.requests.map(\.path) == ["/v1.0/me/drive/root/children", "/v1.0/me/drive/root/children",
                                              "/v1.0/me/drive/items/folder/children"])
        #expect(server.requests[0].query["$top"] == "200" && server.requests[2].query["$top"] == "200")
        #expect(server.requests[0].query["$select"] == "id,name,size,eTag,file,folder")
        #expect(server.requests.allSatisfy { $0.headers["authorization"] == "Bearer onedrive-access-fixture" })
    }

    @Test func aPagingLinkCannotSendTheBearerToAnotherOrigin() async throws {
        let outside = try await CloudStubServer.start { _, _ in .json(#"{"value":[]}"#) }
        defer { outside.stop() }
        let next = outside.address + "/v1.0/me/drive/root/children"
        let server = try await CloudStubServer.start { _, _ in .json(#"{"value":[],"@odata.nextLink":"\#(next)"}"#) }
        defer { server.stop() }
        let drive = provider(server)
        await #expect(throws: CloudError(.invalidResponse, service: .oneDrive).driveError) { _ = try await drive.list(drive.rootFolder) }
        #expect(outside.requests.isEmpty)
    }

    @Test func searchEscapesTheLiteralAndFiltersResultsByNameAndType() async throws {
        let server = try await CloudStubServer.start { _, _ in
            .json("""
                {"value":[
                    {"id":"wanted","name":"时轨之门'&星环战记.mkv","file":{"mimeType":"video/x-matroska"}},
                    {"id":"audio","name":"时轨之门'&星环战记.flac","file":{"mimeType":"audio/flac"}},
                    {"id":"body-match","name":"雾港的回声.mkv","file":{}},
                    {"id":"doc","name":"时轨之门'&星环战记.txt","file":{}}]}
                """)
        }
        defer { server.stop() }
        let drive = provider(server)
        let entries = try await drive.search("时轨之门'&星环战记", videoOnly: true)
        #expect(entries.map(\.itemID) == ["wanted"])
        let request = try #require(server.requests.first)
        #expect(request.path == "/v1.0/me/drive/root/search(q='时轨之门''&星环战记')")
        #expect(request.target.contains("%27%27%26"))
        #expect(request.query["$top"] == "200")
    }

    @Test func fetchesTheFreshDownloadAndVersionOnOpenWithoutForwardingCredentials() async throws {
        let server = try await CloudStubServer.start { request, count in
            if request.path.hasPrefix("/delivery") {
                return .init(status: 206, headers: ["Content-Range": "bytes 0-0/4096"], body: Data([42]))
            }
            if request.query["select"] == "id,size,eTag" {
                return .json(#"{"id":"film","size":4096,"eTag":"etag-fixture"}"#)
            }
            let origin = "http://" + (request.headers["host"] ?? "127.0.0.1:1")
            return .json(#"{"id":"film","name":"雾港的回声.mkv","size":4096,"eTag":"etag-fixture","@microsoft.graph.downloadUrl":"\#(origin)/delivery?lease=fixture-\#(count)"}"#)
        }
        defer { server.stop() }
        let drive = provider(server)
        var stable = source()
        stable.headers = ["Authorization": "Bearer should-stay-local"]
        let fetchedVersion = try await drive.version(of: stable)
        let opened = try await drive.resolve(stable)
        let reopened = try await drive.resolveForOpen(stable, knownFile: true)
        #expect(opened.url.absoluteString == server.address + "/delivery?lease=fixture-2")
        #expect(reopened.url.absoluteString == server.address + "/delivery?lease=fixture-4")
        #expect(opened.headers.isEmpty && reopened.headers.isEmpty)
        #expect(opened.driveID == nil && MediaPersistence.source(opened) == nil)
        #expect(opened.title == stable.title)
        #expect(drive.supportsRanges(for: stable) == true)
        #expect(fetchedVersion == .init(size: 4096, etag: "etag-fixture"))
        #expect(drive.cachedVersion(of: stable) == fetchedVersion)
        let requests = server.requests
        #expect(requests[1].query["select"] == "id,name,size,eTag,@microsoft.graph.downloadUrl")
        #expect(requests[1].headers["authorization"] == "Bearer onedrive-access-fixture")
        #expect(requests[2].headers["authorization"] == nil && requests[4].headers["authorization"] == nil)
        #expect(requests[2].headers["range"] == "bytes=0-0" && requests[4].headers["range"] == "bytes=0-0")
        var attempted = opened
        attempted.headers["Authorization"] = "Bearer should-stay-local"
        #expect(try drive.reauthorize(attempted, for: stable).headers.isEmpty)
    }

    @Test func aFullResponseToTheRangeProbeAnnouncesTheLimitAndDisablesCacheRouting() async throws {
        let server = try await CloudStubServer.start { request, _ in
            if request.path.hasPrefix("/delivery") {
                return .init(status: 200, body: Data(repeating: 42, count: 256 * 1024))
            }
            let origin = "http://" + (request.headers["host"] ?? "127.0.0.1:1")
            return .json(#"{"id":"film","name":"雾港的回声.mkv","size":262144,"eTag":"etag-fixture","@microsoft.graph.downloadUrl":"\#(origin)/delivery?lease=fixture-range"}"#)
        }
        defer { server.stop() }
        let received = CloudLockedBox<String?>(nil)
        let drive = provider(server, notice: { received.set($0) })
        let stable = source()
        let resolved = try await drive.resolveForOpen(stable, knownFile: true, waitForBody: false)
        #expect(resolved.url.path == "/delivery")
        #expect(drive.supportsRanges(for: stable) == false)
        #expect(received.get() == FL("这个网盘文件暂时不能拖动进度"))
        #expect(drive.cachedVersion(of: stable) == nil)
        #expect(try await drive.version(of: stable) == nil)
        #expect(server.requests.count == 2)
    }

    @Test func expiringUnsignedProbeRefreshesOnlyTheSameStableGraphItemAndStopsAfterOneRetry() async throws {
        for firstStatus in [401, 403, 410] {
            for succeeds in [true, false] {
                let server = try await CloudStubServer.start { request, index in
                    if request.path == "/media" {
                        if index == 2 || !succeeds { return .status(firstStatus) }
                        return .init(status: 206, headers: ["Content-Range":"bytes 0-0/8"], body: Data([17]))
                    }
                    let origin = "http://" + (request.headers["host"] ?? "127.0.0.1:1")
                    return .json(#"{"id":"film","size":8,"eTag":"stable-a","@microsoft.graph.downloadUrl":"\#(origin)/media?lease=fixture-\#(index)"}"#)
                }
                defer { server.stop() }
                let drive = provider(server), stable = source()
                if succeeds {
                    let reopened = try await drive.resolve(stable)
                    #expect(reopened.url.query == "lease=fixture-3")
                    #expect(reopened.driveID == nil && MediaPersistence.source(reopened) == nil)
                    #expect(MediaPersistence.source(stable)?.url == stable.url)
                    #expect(drive.supportsRanges(for: stable) == true)
                } else {
                    await #expect(throws: FlayerError.self) { _ = try await drive.resolve(stable) }
                    #expect(drive.cachedVersion(of: stable) == nil)
                }
                let request = server.requests
                #expect(request.map(\.path) == ["/v1.0/me/drive/items/film","/media","/v1.0/me/drive/items/film","/media"])
                #expect(request.filter { $0.path == "/media" }.allSatisfy { $0.headers["authorization"] == nil && $0.headers["range"] == "bytes=0-0" })
                #expect(request.filter { $0.path != "/media" }.allSatisfy { $0.headers["authorization"] == "Bearer onedrive-access-fixture" && $0.headers["range"] == nil })
            }
        }
    }

    @Test func strictRangeMetadataRejectsInvalidTotalsAndTreatsUnknownTotalAsNotSeekable() async throws {
        for field in ["bytes 0-0/9", "bytes 0-0/", "bytes 0-0/-5", "bytes 0-0/0",
                      "bytes 0-0/9223372036854775808", "bytes 1-1/8", "bytes 0-0/8,1-1/8", "bytes 0-0/*"] {
            let server = try await CloudStubServer.start { request, _ in
                if request.path == "/media" { return .init(status: 206, headers: ["Content-Range":field], body: Data([17])) }
                let origin = "http://" + (request.headers["host"] ?? "127.0.0.1:1")
                return .json(#"{"id":"film","size":8,"eTag":"abc","@microsoft.graph.downloadUrl":"\#(origin)/media"}"#)
            }
            defer { server.stop() }
            let drive = provider(server), stable = source()
            if field.hasSuffix("/*") {
                _ = try await drive.resolve(stable)
                #expect(drive.supportsRanges(for: stable) == false)
            } else {
                await #expect(throws: CloudError(.invalidResponse, service: .oneDrive).driveError) { _ = try await drive.resolve(stable) }
            }
            #expect(drive.cachedVersion(of: stable) == nil)
            #expect(server.requests.count == 2)
        }
    }

    @Test func nonzeroSeekKeepsTheRangeOnRenewalAndNeverTreatsAFullCDNBodyAsOffsetBytes() async throws {
        let payload = Data(0..<64)
        for ignoresRange in [false, true] {
            let server = try await CloudStubServer.start { request, index in
                let origin = "http://" + (request.headers["host"] ?? "127.0.0.1:1")
                if request.path != "/media" {
                    return .json(#"{"id":"film","size":64,"eTag":"stable-a","@microsoft.graph.downloadUrl":"\#(origin)/media?lease=fixture-\#(index)"}"#)
                }
                if request.headers["range"] == "bytes=0-0" {
                    return .init(status: 206, headers: ["Content-Range":"bytes 0-0/64"], body: Data([0]))
                }
                if request.query["lease"] == "fixture-1" { return .status(403) }
                if ignoresRange { return .init(status: 200, body: payload) }
                guard let field = request.headers["range"], field.hasPrefix("bytes="),
                      let dash = field.firstIndex(of: "-"),
                      let first = Int(field[field.index(field.startIndex, offsetBy: 6)..<dash]) else { return .status(400) }
                let last = Int(field[field.index(after: dash)...]) ?? 63
                guard first >= 0 && last >= first && last < 64 else { return .status(416) }
                return .init(status: 206, headers: ["Content-Range":"bytes \(first)-\(last)/64"],
                             body: payload.subdata(in: first..<(last + 1)))
            }
            defer { server.stop() }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let drive = provider(server), stable = source(), resolved = try await drive.resolve(stable)
            let id = try #require(RemoteCacheRouting.driveIdentity(driveID: drive.id, stable: stable.url, version: drive.cachedVersion(of: stable)))
            #expect(id.requiresRealSeek)
            let store = RemoteByteStore(root: directory, blockSize: 8, minimumFreeSpace: 0)
            let fetcher = RemoteRangeFetcher(identity: id, store: store, transport: .live(playerIdleTimeout: 5))
            let reader = await fetcher.beginReader(upstream: .init(url: resolved.url, headers: resolved.headers, proxy: .override(nil)), refresh: {
                let renewed = try await drive.resolve(stable)
                return .init(url: renewed.url, headers: renewed.headers, proxy: .override(nil))
            }, persistent: false)
            if ignoresRange {
                await #expect(throws: Error.self) { _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=18-21", range: 18..<22) }
            } else {
                let response = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=18-21", range: 18..<22)
                var received = Data()
                while let part = try await fetcher.read(reader) { received.append(part) }
                #expect(response.status == 206 && response.contentRange == "bytes 18-21/64" && response.contentLength == 4)
                #expect(received == payload.subdata(in: 18..<22))
            }
            await fetcher.endReader(reader)
            let requests = server.requests, deliveries = requests.filter { $0.path == "/media" }
            let dataRequests = deliveries.filter { $0.headers["range"] != "bytes=0-0" }
            #expect(requests.filter { $0.path != "/media" }.map(\.path) == ["/v1.0/me/drive/items/film","/v1.0/me/drive/items/film"])
            #expect(deliveries.allSatisfy { $0.headers["authorization"] == nil })
            #expect(dataRequests.count >= 2)
            if dataRequests.count >= 2 {
                #expect(dataRequests[0].headers["range"] != nil && dataRequests[0].headers["range"] == dataRequests[1].headers["range"])
                #expect(dataRequests[0].query["lease"] != dataRequests[1].query["lease"])
            }
        }
    }

    @Test func siblingSubtitlesComeFromTheParentAndDownloadWithoutBearer() async throws {
        let subtitleContent = Data("1\n00:00:01,000 --> 00:00:02,000\n雾港的回声\n".utf8)
        let server = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/v1.0/me/drive/items/film":
                return .json(#"{"id":"film","parentReference":{"id":"folder"}}"#)
            case "/v1.0/me/drive/items/folder/children":
                return .json(#"{"value":[{"id":"film","name":"雾港的回声.mkv","file":{}},{"id":"sub","name":"雾港的回声.srt","file":{}},{"id":"audio","name":"晴空物语.flac","file":{}}]}"#)
            case "/v1.0/me/drive/items/sub":
                let origin = "http://" + (request.headers["host"] ?? "127.0.0.1:1")
                return .json(#"{"id":"sub","name":"雾港的回声.srt","@microsoft.graph.downloadUrl":"\#(origin)/delivery/sub?lease=fixture-sub"}"#)
            case "/delivery/sub":
                return .init(status: 200, body: subtitleContent)
            default:
                return .status(404)
            }
        }
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let drive = provider(server, downloadDirectory: { directory })
        let stable = source()
        let siblings = try await drive.siblingSidecars(of: stable)
        #expect(siblings.videos == [stable.url])
        #expect(siblings.subtitles.map(\.itemID) == ["sub"])
        #expect(try await drive.siblingSubtitles(of: stable) == siblings.subtitles)
        let entry = try #require(siblings.subtitles.first)
        let subtitle = try await drive.downloadSubtitle(entry)
        #expect(subtitle.lastPathComponent == "雾港的回声.srt")
        #expect(try Data(contentsOf: subtitle) == subtitleContent)
        let requests = server.requests
        #expect(requests.first?.query["$select"] == "id,parentReference")
        #expect(requests.dropLast().allSatisfy { $0.headers["authorization"] == "Bearer onedrive-access-fixture" })
        #expect(requests.last?.headers["authorization"] == nil && requests.last?.headers["range"] == nil)
    }

    @Test func aNeedsSignInIssueRunsTheAccountActionAndInvalidationClearsOwnership() async throws {
        let server = try await CloudStubServer.start { _, _ in .status(500) }
        defer { server.stop() }
        let didStartSignIn = CloudLockedBox(false)
        let drive = provider(server, needsSignIn: { true }, signInAgain: { didStartSignIn.set(true) })
        let error = CloudError(.needsSignIn, service: .oneDrive).driveError
        let issue = try #require(drive.issue(for: error))
        #expect(drive.availability == .needsAttention(issue))
        await #expect(throws: error) { _ = try await drive.list(drive.rootFolder) }
        let action = try #require(issue.action)
        try await drive.performIssueAction(action.id)
        #expect(didStartSignIn.get())
        #expect(server.requests.isEmpty)
        #expect(drive.ownership(of: source().url) != nil)
        drive.invalidate()
        #expect(drive.ownership(of: source().url) == nil)
        #expect(drive.availability == .hidden)
    }
}
