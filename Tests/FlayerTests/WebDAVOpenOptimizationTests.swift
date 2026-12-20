import CoreGraphics
import Foundation
import Network
import os
import Testing
@testable import Flayer

@MainActor
@Suite("WebDAV open optimizations", .serialized, .timeLimit(.minutes(2)))
struct WebDAVOpenOptimizationTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flayer-\(prefix)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func makeCoordinator(in dir: URL, cache: RemoteMediaCache?, persistHistory: Bool = true) -> PlaybackCoordinator {
        let defaults = TemporaryDefaults.make()
        var config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: persistHistory, playbackRangeStorageURL: nil)
        config.similarFiles = .selected
        let coordinator = PlaybackCoordinator(
            configuration: config,
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")),
            commandDefaults: defaults,
            installsCommandRuntime: false
        )
        coordinator.remoteCache = cache
        return coordinator
    }

    nonisolated private static func multistatus(_ rows: [String]) -> Data {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
        \(rows.joined(separator: "\n"))
        </D:multistatus>
        """
        return Data(xml.utf8)
    }

    nonisolated private static func row(href: String, folder: Bool = false, size: Int64? = nil,
                                        etag: String? = nil, modified: String? = nil) -> String {
        var props = folder ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
        if let size { props += "<D:getcontentlength>\(size)</D:getcontentlength>" }
        if let modified { props += "<D:getlastmodified>\(modified)</D:getlastmodified>" }
        if let etag { props += "<D:getetag>\(etag)</D:getetag>" }
        return """
        <D:response>
          <D:href>\(href)</D:href>
          <D:propstat>
            <D:prop>\(props)</D:prop>
            <D:status>HTTP/1.1 200 OK</D:status>
          </D:propstat>
        </D:response>
        """
    }

    nonisolated private static func readURL(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: url)
        let http = try #require(response as? HTTPURLResponse)
        try #require((200...299).contains(http.statusCode), "Unexpected HTTP \(http.statusCode)")
        return data
    }

    // MARK: M11: WebDAV listing version, 5-minute freshness, parallel Depth-0 PROPFIND, 15 s deadline

    // A late, older listing must not overwrite a newer snapshot of this folder, including when
    // the two requests start at the same clock tick. Exercise interactive and passive entry points.
    @Test func review63OlderFolderResponseCannotRestoreOldVersion() async throws {
        let first = OSAllocatedUnfairLock(initialState: true)
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let server = try ConcurrentLoopbackServer { _ in
            let old = first.withLock { value in defer { value = false }; return value }
            if old { started.signal(); _ = release.wait(timeout: .now() + 8) }
            return .init(status: 207, body: Self.multistatus([
                Self.row(href: "/dav/", folder: true),
                Self.row(href: "/dav/Film.mkv", size: 8_589_934_595, etag: old ? "\"A\"" : "\"B\"")
            ]))
        }
        defer { release.signal(); server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "fixture", displayName: "fixture", baseURL: { base },
                                        isQuarkFS: true, clock: { 10 })
        let source = MediaSource(url: base.appendingPathComponent("Film.mkv"))
        let old = Task { try await drive.list(drive.rootFolder) }
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: started.wait(timeout: .now() + 5) == .success)
            }
        }
        try #require(entered)
        let result = await drive.listIfReady(drive.rootFolder)
        #expect(result?.first?.etag == "\"B\"")
        release.signal()
        let older = try await old.value
        #expect(older.first?.etag == "\"A\"")
        #expect(drive.cachedVersion(of: source)?.etag == "\"B\"")
        #expect(drive.cachedVersion(of: source)?.size == 8_589_934_595)
    }

    @Test func review63SuccessfulRefreshForgetsDisappearedFileOnlyInThatFolder() async throws {
        let server = try LoopbackHTTPServer { request in
            let root = request.path
            return .init(status: 207, body: Self.multistatus([
                Self.row(href: root, folder: true),
                Self.row(href: root + "A.mkv", size: 4096, etag: "\"file\"")
            ]))
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "test", displayName: "Test", baseURL: base, credentials: { nil })
        let root = drive.rootFolder
        let other = RemoteDriveFolder(url: base.appendingPathComponent("Series", isDirectory: true))
        let a = MediaSource(url: root.url.appendingPathComponent("A.mkv"))
        let b = MediaSource(url: other.url.appendingPathComponent("A.mkv"))
        _ = try await drive.list(root)
        _ = try await drive.list(other)
        try #require(drive.cachedVersion(of: a) != nil && drive.cachedVersion(of: b) != nil)
        server.setRoute { _ in .init(status: 503) }
        #expect(await drive.listIfReady(root) == nil)
        #expect(drive.cachedVersion(of: a) != nil)
        server.setRoute { _ in .init(status: 207, body: Self.multistatus([Self.row(href: "/dav/", folder: true)])) }
        let empty = await drive.listIfReady(root)
        #expect(empty?.count == 0)
        #expect(drive.cachedVersion(of: a) == nil)
        #expect(drive.cachedVersion(of: b)?.size == 4096)
    }

    @Test func review63ReplacingFileAlsoInvalidatesResolvedDeliveryAddress() async throws {
        try await verifyDeliveryVersion(listed: true)
    }

    @Test func review63UnlistedRedirectRechecksDepthZeroBeforeReusingDeliveryAddress() async throws {
        try await verifyDeliveryVersion(listed: false)
    }

    private func verifyDeliveryVersion(listed: Bool) async throws {
        let dir = try makeTempDir("delivery-version")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = Data(repeating: 0x41, count: 4096), second = Data(repeating: 0x42, count: 4096)
        let cdn = try LoopbackHTTPServer { request in
            .init(body: request.path == "/A.mkv" ? first : second)
        }
        defer { cdn.stop() }
        let target = try await cdn.start()
        let revision = OSAllocatedUnfairLock(initialState: "A")
        let server = try LoopbackHTTPServer { request in
            let name = revision.withLock { $0 }
            if request.method == "PROPFIND" {
                return .init(status: 207, body: Self.multistatus([
                    Self.row(href: "/dav/", folder: true),
                    Self.row(href: "/dav/File.mkv", size: 4096, etag: "\"\(name)\"")
                ]))
            }
            return .redirect(target.appendingPathComponent(name + ".mkv").absoluteString)
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "drive", displayName: "drive", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache"), capacity: 4 * 1024 * 1024,
                                     blockSize: 1024, minimumFreeSpace: 1024)
        let c = makeCoordinator(in: dir, cache: cache)
        defer { c.library.close() }
        c.drives = registry
        let returned = OSAllocatedUnfairLock(initialState: [Data]())
        c.scriptedEngineOpen = { _, media in
            #expect(RemoteCacheRouting.isCacheAddress(media.url))
            let data = try await Self.readURL(media.url)
            returned.withLock { $0.append(data) }
        }
        for version in ["A", "A", "B"] {
            revision.withLock { $0 = version }
            if listed { _ = try await drive.list(drive.rootFolder) }
            try await c.open(.init(source: .url(base.appendingPathComponent("File.mkv")), autoplay: false, enginePreference: .mpv))
            c.close()
            await c.waitForRemoteCacheReleases()
        }
        let response = returned.withLock { $0 }
        #expect(response.count == 3)
        #expect(response.last == second, "Old delivery URL must never populate the new version's byte cache")
        #expect(server.requests.filter { $0.method == "GET" }.count == 2, "A unchanged: reuse; A→B: resolve anew")
        #expect(cdn.requests.contains { $0.path == "/B.mkv" })
        let revalidations = server.requests.filter { $0.method == "PROPFIND" && $0.header("Depth") == "0" }
        #expect(revalidations.count == (listed ? 0 : 3), "Do not add duplicate metadata requests to a reopen")
        await c.shutdown()
    }

    @Test func review63LargeDAVFileRetryAndSeeksCoverBoth32BitBoundaries() async throws {
        let dir = try makeTempDir("large-range")
        defer { try? FileManager.default.removeItem(at: dir) }
        let length = 8_589_934_595 // 8 GiB + 3, generated on demand; no large file or external account.
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let bytes: @Sendable (Range<Int>) -> Data = { part in
            Data(part.map { offset in UInt8(truncatingIfNeeded: offset ^ (offset >> 12) ^ (offset >> 32)) })
        }
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                return .init(status: 207, body: Self.multistatus([
                    Self.row(href: "/dav/", folder: true),
                    Self.row(href: "/dav/Large.mkv", size: Int64(length), etag: "\"large-v1\"")
                ]))
            }
            guard request.method == "GET", request.path == "/dav/Large.mkv",
                  let header = request.header("range"),
                  let part = LoopbackHTTPServer.byteRange(header, length: length) else { return .notFound }
            if header == "bytes=0-3", probes.withLock({ value in value += 1; return value }) == 1 {
                return .init(status: 503, headers: ["Retry-After": "0"])
            }
            guard !part.isEmpty else { return .init(status: 416, headers: ["Content-Range": "bytes */\(length)"]) }
            let end = min(part.upperBound, part.lowerBound + 256 * 1024)
            return .init(status: 206, headers: [
                "Content-Range": "bytes \(part.lowerBound)-\(end - 1)/\(length)",
                "Content-Type": "video/x-matroska", "ETag": "\"large-v1\""
            ], body: bytes(part.lowerBound..<end))
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "fixture", displayName: "fixture", baseURL: { base },
                                        requestCredentials: { _ in nil }, isQuarkFS: true)
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let entry = try #require(try await drive.list(drive.rootFolder).first)
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache"), capacity: 64 * 1024 * 1024,
                                     blockSize: 64 * 1024, minimumFreeSpace: 1024)
        let c = makeCoordinator(in: dir, cache: cache)
        defer { c.library.close() }
        c.drives = registry
        c.scriptedEngineOpen = { _, media in
            try #require(RemoteCacheRouting.isCacheAddress(media.url))
            for selected in [0..<5, 4_294_967_293..<4_294_967_301, (length - 7)..<length, 4_294_967_296..<4_294_967_304] {
                let response = try await RemoteCacheWiringTests.read(media.url,
                    range: "bytes=\(selected.lowerBound)-\(selected.upperBound - 1)")
                #expect(response.status == 206)
                #expect(response.body == bytes(selected))
            }
            let outOfBounds = try await RemoteCacheWiringTests.read(media.url, range: "bytes=\(length)-")
            #expect(outOfBounds.status == 416 && outOfBounds.body.isEmpty)
        }
        try await c.open(.init(source: .url(entry.url), autoplay: false, enginePreference: .mpv))
        #expect(probes.withLock { $0 } == 2, "One bounded retry, not an unbounded retry loop")
        #expect(c.remoteCacheRoute?.identity.totalLength == Int64(length))
        c.close()
        await c.waitForRemoteCacheReleases()
        await c.shutdown()
    }

    @Test func review63RangeProbeRequiresMatchingFirstByteAndTotal() throws {
        let url = try #require(URL(string: "https://fixture.invalid/file.mkv"))
        func probe(_ contentRange: String, length: String = "1") throws -> RemoteCacheProbeResult? {
            let http = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": contentRange, "Content-Length": length, "ETag": "\"valid\""]))
            return RemoteCacheProbe.result(http, ranged: true)
        }
        #expect(try probe("bytes 0-0/8589934595")?.totalLength == 8_589_934_595)
        let unknown = try #require(try probe("bytes 0-0/*"))
        #expect(unknown.totalLength == nil)
        for invalid in ["bytes 1-1/9", "bytes 0-3/9", "bytes */9", "bytes nope/9", "bytes 0-0/0", "bytes 0-0/bad/9"] {
            #expect(try probe(invalid) == nil, "bad 206: \(invalid)")
        }
        #expect(try probe("bytes 0-0/9", length: "2") == nil)
    }

    @Test func review63RejectsIncompleteDAVSubtitlesWithoutLeavingCopies() async throws {
        let dir = try makeTempDir("incomplete-subtitle")
        let server = try LoopbackHTTPServer { request in
            if request.header("range") != nil { return .init(body: Data("header".utf8)) }
            switch request.path {
            case "/empty.srt": return .init(status: 204)
            case "/zero.srt": return .init(status: 200)
            case "/partial.srt": return .init(status: 206, headers: ["Content-Range":"bytes 0-2/42"], body: Data("bad".utf8))
            case "/okay.srt": return .init(status: 206, headers: ["Content-Range":"bytes 0-3/4"], body: Data("full".utf8))
            default: return .init(body: Data("other".utf8), chunked: true)
            }
        }
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let base = try await server.start()
        let client = WebDAVClient(baseURL: base, authorization: { _ in nil }, downloadDirectory: { dir })
        for name in ["empty.srt", "zero.srt", "partial.srt"] {
            await #expect(throws: FlayerError.self) { _ = try await client.download(base.appendingPathComponent(name)) }
        }
        let saved = try await client.download(base.appendingPathComponent("okay.srt"))
        #expect(try Data(contentsOf: saved) == Data("full".utf8))
        let chunked = try await client.download(base.appendingPathComponent("chunked.srt"))
        #expect(try Data(contentsOf: chunked) == Data("other".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    }

    @Test func folderListingRequestsGetETagAndPopulatesEntryETag() async throws {
        let sawBody = OSAllocatedUnfairLock(initialState: "")
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                sawBody.withLock { $0 = String(decoding: request.body, as: UTF8.self) }
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: "/dav/", folder: true, etag: "\"dir-etag\""),
                                 Self.row(href: "/dav/Sub/", folder: true, etag: "\"sub-etag\""),
                                 Self.row(href: "/dav/Movie.mkv", size: 4096, etag: "\"movie-v1\"",
                                          modified: "Wed, 01 Jan 2025 00:00:00 GMT")
                             ]))
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")

        let client = WebDAVClient(baseURL: base, authorization: { _ in nil })
        let entries = try await client.list(base)
        let propfindXML = sawBody.withLock { $0 }
        #expect(propfindXML.contains("<D:getetag/>"), "Listing PROPFIND must ask for getetag, got: \(propfindXML)")
        let folder = try #require(entries.first { $0.kind == .folder })
        let movie = try #require(entries.first { $0.kind == .media })
        #expect(folder.etag == nil)
        #expect(movie.etag == "\"movie-v1\"")
        #expect(movie.size == 4096)
    }

    @Test func freshListingVersionSkipsDepthZeroPROPFINDAndStaleListingTriggersIt() async throws {
        let dir = try makeTempDir("m11-freshness")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(repeating: 0x3A, count: 4096)
        let clockNow = OSAllocatedUnfairLock(initialState: TimeInterval(1_000))

        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "1" {
                    return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                                 body: Self.multistatus([
                                     Self.row(href: "/dav/", folder: true),
                                     Self.row(href: "/dav/Film.mkv", size: Int64(payload.count), etag: "\"film-v1\"",
                                              modified: "Wed, 01 Jan 2025 00:00:00 GMT")
                                 ]))
                }
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: "/dav/Film.mkv", size: Int64(payload.count), etag: "\"film-v1\"",
                                          modified: "Wed, 01 Jan 2025 00:00:00 GMT")
                             ]))
            }
            if request.path == "/dav/Film.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"film-v1\""], body: payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Film.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:m11", displayName: "M11", baseURL: { base },
                                           credentials: { nil }, isQuarkFS: false,
                                           clock: { clockNow.withLock { $0 } })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry
        coordinator.scriptedEngineOpen = { _, media in
            #expect(RemoteCacheRouting.isCacheAddress(media.url))
            let bytes = try await Self.readURL(media.url)
            #expect(bytes == payload)
        }

        // 1. List the folder at t = 1000, then open at t = 1300 (exactly 5 minutes old): 0 Depth-0 PROPFINDs.
        _ = try await provider.list(provider.rootFolder)
        server.clearRequests()
        clockNow.withLock { $0 = 1_300 }
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(coordinator.remoteCacheRoute != nil)
        let depth0Fresh = server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }
        #expect(depth0Fresh.isEmpty, "Fresh listing (<= 5 min) must not issue Depth-0 PROPFIND, saw: \(depth0Fresh)")
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 2. Advance past 5 minutes (t = 1301): stale listing must trigger a Depth-0 PROPFIND.
        server.clearRequests()
        clockNow.withLock { $0 = 1_301 }
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(coordinator.remoteCacheRoute != nil)
        let depth0Stale = server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }
        #expect(depth0Stale.count == 1, "Listing older than 5 minutes must issue Depth-0 PROPFIND")
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 3. New provider instance (simulates a new app run): has no listing memory, issues Depth-0 PROPFIND.
        let freshRunProvider = WebDAVDriveProvider(id: "webdav:m11", displayName: "M11", baseURL: { base },
                                                   credentials: { nil }, isQuarkFS: false,
                                                   clock: { clockNow.withLock { $0 } })
        registry.setProviders([freshRunProvider], for: .webDAV)
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        let depth0NewRun = server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }
        #expect(depth0NewRun.count == 1, "Fresh app run with no listing must issue Depth-0 PROPFIND")
        await coordinator.shutdown()
    }

    @Test func listingFreshnessExpiresAcrossMacSleepAndTriggersDepthZeroPROPFIND() async throws {
        // Default clock is sleep-inclusive ContinuousClock (monotonic and non-negative).
        let c0 = WebDAVDriveProvider.continuousClockSeconds()
        let c1 = WebDAVDriveProvider.continuousClockSeconds()
        #expect(c0 >= 0 && c1 >= c0)

        let dir = try makeTempDir("m11-sleep-clock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payloadA = Data(repeating: 0x21, count: 4096)
        let payloadB = Data(repeating: 0x42, count: 4096)

        struct FileState: Sendable {
            var payload: Data
            var etag: String
        }
        let state = OSAllocatedUnfairLock(initialState: FileState(payload: payloadA, etag: "\"sleep-v1\""))
        let baseInstant = ContinuousClock().now
        let sleepOffset = OSAllocatedUnfairLock(initialState: Duration.zero)
        let retryPolicy = WebDAVRetryPolicy(now: { baseInstant.advanced(by: sleepOffset.withLock { $0 }) })

        let server = try LoopbackHTTPServer { request in
            let current = state.withLock { $0 }
            if request.method == "PROPFIND" {
                let rows = request.header("depth") == "1"
                    ? [Self.row(href: "/dav/", folder: true),
                       Self.row(href: "/dav/Sleep.mkv", size: Int64(current.payload.count), etag: current.etag)]
                    : [Self.row(href: "/dav/Sleep.mkv", size: Int64(current.payload.count), etag: current.etag)]
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus(rows))
            }
            if request.path == "/dav/Sleep.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": current.etag], body: current.payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Sleep.mkv")

        // Build the provider through its public initializer WITHOUT a `clock:` argument so the
        // production default clock path (driven by `retryPolicy.now`, a ContinuousClock instant) is exercised.
        let provider = WebDAVDriveProvider(id: "webdav:sleep", displayName: "Sleep", baseURL: base,
                                           credentials: { nil }, retryPolicy: retryPolicy)
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry

        let received = OSAllocatedUnfairLock(initialState: Data())
        coordinator.scriptedEngineOpen = { _, media in
            #expect(RemoteCacheRouting.isCacheAddress(media.url))
            let bytes = try await Self.readURL(media.url)
            received.withLock { $0 = bytes }
        }

        // 1. List and open before sleep: fresh listing skips Depth-0 PROPFIND and caches payload A.
        _ = try await provider.list(provider.rootFolder)
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        let identityBeforeSleep = try #require(coordinator.remoteCacheRoute?.identity)
        #expect(received.withLock { $0 } == payloadA)
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }.isEmpty)
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 2. Replace with same-size payload B while the Mac sleeps for 1 hour (continuous clock advances +3600 s).
        state.withLock { $0 = FileState(payload: payloadB, etag: "\"sleep-v2\"") }
        sleepOffset.withLock { $0 = .seconds(3_600) }
        #expect(provider.cachedVersion(of: MediaSource(url: fileURL, kind: .url)) == nil,
                "Listing from before a 1-hour sleep must expire on wake")

        // 3. Re-open WITHOUT re-listing: Depth-0 PROPFIND must run, pick new identity, and deliver payload B.
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        let identityAfterSleep = try #require(coordinator.remoteCacheRoute?.identity)
        let depth0AfterSleep = server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }
        #expect(depth0AfterSleep.count == 1, "Opening after 1 hour of sleep must make a per-file Depth-0 PROPFIND")
        #expect(identityAfterSleep != identityBeforeSleep)
        #expect(received.withLock { $0 } == payloadB, "Must serve replaced file bytes after sleep, not old cached blocks")
        await coordinator.shutdown()
    }

    @Test func multistatusWithGetETagIn404PropstatStillListsFileWithoutETag() async throws {
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>/dav/</D:href>
                    <D:propstat>
                      <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                    <D:propstat>
                      <D:prop><D:getetag/></D:prop>
                      <D:status>HTTP/1.1 404 Not Found</D:status>
                    </D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>/dav/NoETag.mkv</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:resourcetype/>
                        <D:getcontentlength>8192</D:getcontentlength>
                        <D:getlastmodified>Wed, 01 Jan 2025 00:00:00 GMT</D:getlastmodified>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                    <D:propstat>
                      <D:prop><D:getetag/></D:prop>
                      <D:status>HTTP/1.1 404 Not Found</D:status>
                    </D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>/dav/Bogus404ETag.mkv</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:resourcetype/>
                        <D:getcontentlength>4096</D:getcontentlength>
                        <D:getlastmodified>Thu, 02 Jan 2025 00:00:00 GMT</D:getlastmodified>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                    <D:propstat>
                      <D:prop><D:getetag>"ignored-404"</D:getetag></D:prop>
                      <D:status>HTTP/1.1 404 Not Found</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                """
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(xml.utf8))
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")

        let client = WebDAVClient(baseURL: base, authorization: { _ in nil })
        let entries = try await client.list(base)
        #expect(entries.count == 2)
        let first = try #require(entries.first { $0.name == "NoETag.mkv" })
        #expect(first.kind == .media)
        #expect(first.size == 8192)
        #expect(first.modified != nil)
        #expect(first.etag == nil)
        let second = try #require(entries.first { $0.name == "Bogus404ETag.mkv" })
        #expect(second.kind == .media)
        #expect(second.size == 4096)
        #expect(second.modified != nil)
        #expect(second.etag == nil, "A getetag inside a 404 propstat must be ignored")
    }

    @Test func replacedFileOfSameSizeInFreshListingGetsNewIdentityAndServesNoOldBlocks() async throws {
        let dir = try makeTempDir("m11-same-size-replace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payloadA = Data(repeating: 0x11, count: 4096)
        let payloadB = Data(repeating: 0x22, count: 4096)
        let payloadC = Data(repeating: 0x33, count: 4096)

        struct ServerState: Sendable {
            var payload: Data
            var etag: String?
            var modified: String
        }
        let state = OSAllocatedUnfairLock(initialState: ServerState(
            payload: payloadA, etag: "\"same-size-v1\"", modified: "Wed, 01 Jan 2025 00:00:00 GMT"
        ))

        let server = try LoopbackHTTPServer { request in
            let current = state.withLock { $0 }
            if request.method == "PROPFIND" {
                let rows = request.header("depth") == "1"
                    ? [Self.row(href: "/dav/", folder: true),
                       Self.row(href: "/dav/SameSize.mkv", size: Int64(current.payload.count),
                                etag: current.etag, modified: current.modified)]
                    : [Self.row(href: "/dav/SameSize.mkv", size: Int64(current.payload.count),
                                etag: current.etag, modified: current.modified)]
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus(rows))
            }
            if request.path == "/dav/SameSize.mkv" {
                var headers = ["Content-Type": "video/x-matroska"]
                if let etag = current.etag { headers["ETag"] = etag }
                return .init(status: 200, headers: headers, body: current.payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("SameSize.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:replace", displayName: "Replace", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry

        let received = OSAllocatedUnfairLock(initialState: Data())
        coordinator.scriptedEngineOpen = { _, media in
            #expect(RemoteCacheRouting.isCacheAddress(media.url))
            let data = try await Self.readURL(media.url)
            received.withLock { $0 = data }
        }

        // 1. Initial version A: list -> open -> fully cached in RemoteMediaCache.
        _ = try await provider.list(provider.rootFolder)
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        let identityA = try #require(coordinator.remoteCacheRoute?.identity)
        #expect(received.withLock { $0 } == payloadA)
        #expect(await cache.coveredRanges(for: identityA) == [0..<Int64(payloadA.count)])
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }.isEmpty)
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 2. Replace with same-size payload B (new strong ETag), re-list -> new identity, zero old blocks served.
        state.withLock {
            $0.payload = payloadB
            $0.etag = "\"same-size-v2\""
        }
        _ = try await provider.list(provider.rootFolder)
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        let identityB = try #require(coordinator.remoteCacheRoute?.identity)
        #expect(identityB != identityA, "Replaced same-size file with new ETag must get a new cache identity")
        #expect(received.withLock { $0 } == payloadB, "Must deliver new bytes and zero blocks from old version")
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }.isEmpty)
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 3. Replace with same-size payload C (weak ETag + newer modified), re-list -> falls back to modified, new identity.
        state.withLock {
            $0.payload = payloadC
            $0.etag = "W/\"weak-same\""
            $0.modified = "Thu, 02 Jan 2025 00:00:00 GMT"
        }
        _ = try await provider.list(provider.rootFolder)
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        let identityC = try #require(coordinator.remoteCacheRoute?.identity)
        #expect(identityC != identityB && identityC != identityA)
        #expect(received.withLock { $0 } == payloadC)
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }.isEmpty)

        await coordinator.shutdown()
    }

    @Test func weakETagFallsBackToModifiedAndMissingValidatorsPlayWithoutCache() async throws {
        let dir = try makeTempDir("m11-validators")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(repeating: 0x55, count: 4096)

        struct EntryMeta: Sendable {
            var etag: String?
            var modified: String?
        }
        let meta = OSAllocatedUnfairLock(initialState: EntryMeta(etag: "\"valid-v1\"", modified: nil))

        let server = try LoopbackHTTPServer { request in
            let current = meta.withLock { $0 }
            if request.method == "PROPFIND" {
                let rows = request.header("depth") == "1"
                    ? [Self.row(href: "/dav/", folder: true),
                       Self.row(href: "/dav/Clip.mkv", size: Int64(payload.count), etag: current.etag, modified: current.modified)]
                    : [Self.row(href: "/dav/Clip.mkv", size: Int64(payload.count), etag: current.etag, modified: current.modified)]
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus(rows))
            }
            if request.path == "/dav/Clip.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska"], body: payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Clip.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:val", displayName: "Val", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry
        let openedURLs = OSAllocatedUnfairLock(initialState: [URL]())
        coordinator.scriptedEngineOpen = { _, media in
            openedURLs.withLock { $0.append(media.url) }
            _ = try await Self.readURL(media.url)
        }

        // 1. Seed a valid listing entry first, then re-list with ONLY a weak ETag and no modified date:
        //    the stale valid entry must be evicted, never treated as "same", and playback must bypass the cache.
        _ = try await provider.list(provider.rootFolder)
        #expect(provider.cachedVersion(of: MediaSource(url: fileURL, kind: .url)) != nil)

        meta.withLock { $0 = EntryMeta(etag: "W/\"only-weak\"", modified: nil) }
        _ = try await provider.list(provider.rootFolder)
        #expect(provider.cachedVersion(of: MediaSource(url: fileURL, kind: .url)) == nil)

        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(coordinator.remoteCacheRoute == nil, "Weak ETag with no modified date must never use the byte cache")
        #expect(openedURLs.withLock { $0.last } == fileURL)
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 2. Neither ETag nor modified: also plays directly without the cache.
        meta.withLock { $0 = EntryMeta(etag: nil, modified: nil) }
        _ = try await provider.list(provider.rootFolder)
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(coordinator.remoteCacheRoute == nil, "Missing both ETag and modified must never use the byte cache")
        #expect(openedURLs.withLock { $0.last } == fileURL)
        coordinator.close()
        await coordinator.waitForRemoteCacheReleases()

        // 3. Weak ETag WITH modified: falls back to modified and caches with zero Depth-0 PROPFIND.
        meta.withLock { $0 = EntryMeta(etag: "W/\"weak-fallback\"", modified: "Fri, 03 Jan 2025 12:00:00 GMT") }
        _ = try await provider.list(provider.rootFolder)
        server.clearRequests()
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(coordinator.remoteCacheRoute != nil)
        #expect(RemoteCacheRouting.isCacheAddress(try #require(openedURLs.withLock { $0.last })))
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "0" }.isEmpty)

        await coordinator.shutdown()
    }

    @Test func missingListingStartsDepthZeroPROPFINDConcurrentlyWithFirstByteProbe() async throws {
        let dir = try makeTempDir("m11-parallel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(repeating: 0x77, count: 4096)

        // Hold the probe GET until the Depth-0 PROPFIND arrives on the server.
        // If Depth-0 PROPFIND ran after the probe, this test would deadlock until timeout.
        let propfindArrived = DispatchSemaphore(value: 0)
        let probeSawConcurrentPropfind = OSAllocatedUnfairLock(initialState: false)
        let firstProbeHeld = OSAllocatedUnfairLock(initialState: false)

        let server = try ConcurrentLoopbackServer { request in
            if request.method == "PROPFIND", request.header("depth") == "0" {
                propfindArrived.signal()
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: "/dav/Parallel.mkv", size: Int64(payload.count), etag: "\"par-v1\"")
                             ]))
            }
            if request.method == "GET", request.path == "/dav/Parallel.mkv" {
                let isFirstProbe = firstProbeHeld.withLock { seen -> Bool in
                    guard !seen else { return false }
                    seen = true
                    return true
                }
                if isFirstProbe {
                    let signaled = propfindArrived.wait(timeout: .now() + 5) == .success
                    probeSawConcurrentPropfind.withLock { $0 = signaled }
                }
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"par-v1\""], body: payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Parallel.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:parallel", displayName: "Parallel", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry
        coordinator.scriptedEngineOpen = { _, media in
            #expect(RemoteCacheRouting.isCacheAddress(media.url))
            let bytes = try await Self.readURL(media.url)
            #expect(bytes == payload)
        }

        // Open WITHOUT listing first: probe GET and Depth-0 PROPFIND must run concurrently.
        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(probeSawConcurrentPropfind.withLock { $0 },
                "Depth-0 PROPFIND must start concurrently with the first-byte probe when listing version is missing")
        #expect(coordinator.remoteCacheRoute != nil)
        await coordinator.shutdown()
    }

    @Test func driveVersionDeadlineIs15SecondsWhileMetadataDeadlineStays5Seconds() async throws {
        #expect(RemoteCacheRouting.driveVersionDeadline == .seconds(15))
        #expect(RemoteCacheRouting.metadataDeadline == .seconds(5))

        let dir = try makeTempDir("m11-deadline")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(repeating: 0x44, count: 4096)
        let releasePropfind = DispatchSemaphore(value: 0)
        defer { releasePropfind.signal() }

        let server = try ConcurrentLoopbackServer { request in
            if request.method == "PROPFIND", request.header("depth") == "0" {
                _ = releasePropfind.wait(timeout: .now() + 5)
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: "/dav/SlowPropfind.mkv", size: Int64(payload.count), etag: "\"slow-v1\"")
                             ]))
            }
            if request.method == "GET", request.path == "/dav/SlowPropfind.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"slow-v1\""], body: payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("SlowPropfind.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:deadline", displayName: "Deadline", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        // Pin the coordinator's own default deadlines before overriding them for the fast-timeout probe.
        #expect(coordinator.driveVersionDeadline == .seconds(15))
        #expect(coordinator.remoteCacheMetadataDeadline == .seconds(5))
        coordinator.drives = registry
        coordinator.driveVersionDeadline = .milliseconds(150)

        let openedURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
        coordinator.scriptedEngineOpen = { _, media in
            openedURL.withLock { $0 = media.url }
            _ = try await Self.readURL(media.url)
        }

        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        #expect(coordinator.remoteCacheRoute == nil, "Timed-out drive version check must fall back to direct playback")
        #expect(openedURL.withLock { $0 } == fileURL)
        await coordinator.shutdown()
    }

    @Test func webAndDirectURLProbesStillUseMetadataDeadlineNotDriveVersionDeadline() async throws {
        let dir = try makeTempDir("m11-web-direct-deadline")
        defer { try? FileManager.default.removeItem(at: dir) }
        let releaseProbe = DispatchSemaphore(value: 0)
        defer {
            releaseProbe.signal()
            releaseProbe.signal()
            releaseProbe.signal()
        }

        let server = try ConcurrentLoopbackServer { request in
            _ = releaseProbe.wait(timeout: .now() + 5)
            return .init(status: 200, headers: ["Content-Type": "video/mp4", "ETag": "\"late\""], body: Data(count: 1024))
        }
        defer { server.stop() }
        let origin = try await server.start()
        let directURL = origin.appendingPathComponent("direct/movie.mkv")
        let webMediaURL = origin.appendingPathComponent("web/video.mp4")
        let webPage = try #require(URL(string: "https://video.example.invalid/watch/deadline-1"))

        actor SlowProbeWebAdapter: LiveSiteAdapter {
            nonisolated let platform = FlayerLivePlatformInfo(id: "deadline-fixture", displayName: "Deadline", brandColorHex: 0)
            let page: URL
            let mediaURL: URL
            init(page: URL, mediaURL: URL) { self.page = page; self.mediaURL = mediaURL }
            nonisolated func match(_ url: URL) -> FlayerLivePlatformMatch? {
                url == page ? .init(platform: platform, roomID: "d1", normalizedURL: url) : nil
            }
            func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
                .init(platform: platform, roomID: "d1", pageURL: page, title: "Slow Probe", status: .replay)
            }
            func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
                [LiveStreamCandidate(id: "d1.720", variantID: "d1.720", label: "720p", url: mediaURL,
                                     transport: .http, container: "mp4", lineID: "l1", height: 720)]
            }
        }

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.liveResolver = NativeLiveResolver(
            registry: .init(adapters: [SlowProbeWebAdapter(page: webPage, mediaURL: webMediaURL)]),
            session: .init(store: LiveSessionStore()),
            capabilities: .init()
        )
        // Drive deadline stays at the full 15 s; metadata deadline is tightened to 150 ms.
        coordinator.driveVersionDeadline = .seconds(15)
        coordinator.remoteCacheMetadataDeadline = .milliseconds(150)

        let openedURLs = OSAllocatedUnfairLock(initialState: [URL]())
        coordinator.scriptedEngineOpen = { _, media in
            openedURLs.withLock { $0.append(media.url) }
        }

        // 1. Direct URL probe must obey metadataDeadline (150 ms), NOT driveVersionDeadline (15 s).
        let directStart = ContinuousClock.now
        try await coordinator.open(.init(source: .url(directURL), autoplay: false, enginePreference: .mpv))
        let directElapsed = ContinuousClock.now - directStart
        #expect(directElapsed < .seconds(2), "Direct URL probe should hit 150 ms metadataDeadline, took \(directElapsed)")
        #expect(coordinator.remoteCacheRoute == nil)
        #expect(openedURLs.withLock { $0.last } == directURL)

        // 2. Web rendition probe must also obey metadataDeadline (150 ms), NOT driveVersionDeadline (15 s).
        let webStart = ContinuousClock.now
        try await coordinator.open(.init(source: .url(webPage), autoplay: false, enginePreference: .mpv))
        let webElapsed = ContinuousClock.now - webStart
        #expect(webElapsed < .seconds(2), "Web rendition probe should hit 150 ms metadataDeadline, took \(webElapsed)")
        #expect(coordinator.remoteCacheRoute == nil)
        #expect(openedURLs.withLock { $0.last } == webMediaURL)

        await coordinator.shutdown()
    }

    // MARK: S12: First-byte probe asks bytes=0-3; skips body wait only when cache route is expected

    @Test func openProbeRequestsBytes0To3Accepts200And416AndControlsBodyWaitByCacheExpectation() async throws {
        let dir = try makeTempDir("s12-probe-conditions")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Range header is bytes=0-3, and 200, 206, 416 are all accepted.
        let replyStatus = OSAllocatedUnfairLock(initialState: 206)
        let server = try LoopbackHTTPServer { request in
            let status = replyStatus.withLock { $0 }
            switch status {
            case 200:
                return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: Data("RIFF".utf8), advertisesRanges: false)
            case 416:
                return .init(status: 416, headers: ["Content-Range": "bytes */0"], body: Data())
            default:
                return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: Data("RIFF1234".utf8))
            }
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Clip.wav")
        let provider = WebDAVDriveProvider(id: "webdav:s12-range", displayName: "S12", baseURL: base, credentials: { nil })

        for status in [206, 200, 416] {
            server.clearRequests()
            replyStatus.withLock { $0 = status }
            let resolved = try await provider.resolveForOpen(MediaSource(url: fileURL, kind: .url), knownFile: false, waitForBody: true)
            #expect(resolved.url == fileURL)
            #expect(server.requests.count == 1)
            #expect(server.requests.first?.header("range") == "bytes=0-3", "Status \(status) probe must ask bytes=0-3")
        }

        // 2. Coordinator passes waitForBody == !expectsCache across all 4 S12 conditions.
        final class WaitForBodySpyResolver: RemoteDriveResolving, @unchecked Sendable {
            let ownedOrigin: URL
            let recordedWaitForBody = OSAllocatedUnfairLock(initialState: [Bool]())
            init(ownedOrigin: URL) { self.ownedOrigin = ownedOrigin }
            func owns(_ url: URL) -> Bool { url.host == ownedOrigin.host && url.port == ownedOrigin.port }
            func driveID(of url: URL) -> String? { owns(url) ? "spy" : nil }
            func resolve(_ source: MediaSource) async throws -> MediaSource { source }
            func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource { source }
            func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
                recordedWaitForBody.withLock { $0.append(waitForBody) }
                return source
            }
        }

        let spy = WaitForBodySpyResolver(ownedOrigin: origin)
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = spy
        coordinator.scriptedEngineOpen = { _, _ in }

        func probeWaitFlag(engine: FlayerEngineKind) async throws -> Bool {
            spy.recordedWaitForBody.withLock { $0.removeAll() }
            coordinator.driveResolutionCache = DriveResolutionCache()
            try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
            let flags = spy.recordedWaitForBody.withLock { $0 }
            try #require(flags.count == 1)
            return flags[0]
        }

        // Cache enabled + mpv -> expected to cache -> waitForBody == false
        #expect(try await probeWaitFlag(engine: .mpv) == false)
        // Cache enabled + AVFoundation (no AirPlay) -> expected to cache -> waitForBody == false
        #expect(try await probeWaitFlag(engine: .avfoundation) == false)

        // Diagnostic log ON + mpv -> not expected to cache -> waitForBody == true
        coordinator.diagnosticLogEnabled = { true }
        #expect(try await probeWaitFlag(engine: .mpv) == true)
        coordinator.diagnosticLogEnabled = nil

        // AirPlay intended + AVFoundation -> not expected to cache -> waitForBody == true
        coordinator.route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true, isPlaying: true)
        #expect(coordinator.route.airPlayIntended)
        #expect(try await probeWaitFlag(engine: .avfoundation) == true)
        coordinator.route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: false, isPlaying: false)

        // Cache configured disabled -> not expected to cache -> waitForBody == true
        await cache.configure(enabled: false, capacity: 4 * 1024 * 1024)
        #expect(try await probeWaitFlag(engine: .mpv) == true)
        await cache.configure(enabled: true, capacity: 4 * 1024 * 1024)

        // Cache nil -> not expected to cache -> waitForBody == true
        coordinator.remoteCache = nil
        #expect(try await probeWaitFlag(engine: .mpv) == true)

        await coordinator.shutdown()
    }

    @Test func probeWithWaitForBodyFalseReturnsImmediatelyOn206HeadersWithoutBodyBytes() async throws {
        let sawRange = OSAllocatedUnfairLock<String?>(initialState: nil)
        let config = BodyHoldURLProtocol.configuration { request in
            sawRange.withLock { $0 = request.value(forHTTPHeaderField: "Range") }
            return HTTPURLResponse(
                url: request.url!,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "video/x-matroska",
                    "Content-Range": "bytes 0-3/65536",
                    "Content-Length": "4",
                    "Accept-Ranges": "bytes"
                ]
            )!
        }
        let base = URL(string: "https://dav-hold.example.invalid/dav/")!
        let file = base.appendingPathComponent("Stalled.mkv")
        let provider = WebDAVDriveProvider(
            id: "webdav:s12-hold", displayName: "Hold", baseURL: { base },
            configuration: { config }, isQuarkFS: false, firstByteTimeout: 30
        )

        // With waitForBody: false, the probe cancels and returns as soon as 206 headers arrive,
        // without waiting for body bytes or the 30 s firstByteTimeout.
        let started = ProcessInfo.processInfo.systemUptime
        let resolved = try await provider.resolveForOpen(MediaSource(url: file, kind: .url), knownFile: false, waitForBody: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(resolved.url == file)
        #expect(sawRange.withLock { $0 } == "bytes=0-3")
        #expect(elapsed < 5.0, "waitForBody: false must return immediately on headers, took \(elapsed)s")
    }

    @Test func cacheExpectedOpenEmptyBodyReportsDriveFileBodyFailureOnBothCacheAndDirectFallbackPaths() async throws {
        let dir = try makeTempDir("s12-empty-body")
        defer { try? FileManager.default.removeItem(at: dir) }
        let announcedSize: Int64 = 65_536

        for isQuarkFS in [false, true] {
            let includeETag = OSAllocatedUnfairLock(initialState: true)
            let holdPropfind = OSAllocatedUnfairLock(initialState: false)
            let releasePropfind = DispatchSemaphore(value: 0)
            defer { releasePropfind.signal() }
            let server = try EmptyBodyLoopbackServer { request in
                if request.method == "PROPFIND" {
                    if holdPropfind.withLock({ $0 }) {
                        _ = releasePropfind.wait(timeout: .now() + 5)
                    }
                    let etag = includeETag.withLock { $0 } ? "\"empty-v1\"" : nil
                    return .init(
                        statusLine: "HTTP/1.1 207 Multi-Status",
                        headers: [("Content-Type", "application/xml; charset=utf-8")],
                        body: Self.multistatus([Self.row(href: request.path, size: announcedSize, etag: etag)])
                    )
                }
                return .init(
                    statusLine: "HTTP/1.1 206 Partial Content",
                    headers: [
                        ("Content-Type", "video/x-matroska"),
                        ("Content-Range", "bytes 0-\(announcedSize - 1)/\(announcedSize)"),
                        ("Content-Length", "\(announcedSize)"),
                        ("Accept-Ranges", "bytes"),
                        ("Connection", "close")
                    ],
                    body: Data()
                )
            }
            defer { server.stop() }
            let origin = try await server.start()
            let fileURL = origin.appendingPathComponent("Movies/NoData.mkv")

            let provider = WebDAVDriveProvider(
                id: isQuarkFS ? "quarkfs" : "webdav:s12-empty",
                displayName: isQuarkFS ? "QuarkFS" : "WebDAV",
                baseURL: { origin },
                isQuarkFS: isQuarkFS
            )
            let registry = RemoteDriveRegistry()
            registry.setProviders([provider], for: isQuarkFS ? .quarkFS : .webDAV)

            let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache-\(isQuarkFS)", isDirectory: true),
                                         capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
            let coordinator = makeCoordinator(in: dir, cache: cache)
            defer { coordinator.library.close() }
            coordinator.drives = registry

            // Path 1: Cache-expected open that runs through the byte cache (PROPFIND has strong ETag).
            includeETag.withLock { $0 = true }
            holdPropfind.withLock { $0 = false }
            server.clearRequests()
            var cacheAttempts = 0
            coordinator.scriptedEngineOpen = { _, media in
                cacheAttempts += 1
                #expect(RemoteCacheRouting.isCacheAddress(media.url), "Must open through cache route first")
                do {
                    _ = try await Self.readURL(media.url)
                } catch {
                    throw MPVBackendError.operation("unrecognized file format")
                }
            }
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure through cache route (isQuarkFS=\(isQuarkFS))")
            } catch let error as FlayerError {
                #expect(error.category == .network)
                #expect(error.message == DriveFileBodyFailure.title)
                #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: isQuarkFS))
            }
            #expect(cacheAttempts == 1, "Must not fall back to direct after confirmed empty cache body")
            #expect(server.requests.contains { $0.method == "GET" && $0.header("range") == "bytes=0-3" })

            // Path 2 (open:F2): Cache-expected open whose route cannot be made (PROPFIND omits validators).
            // The initial probe skipped body wait, so the body check must run BEFORE the direct engine open
            // (zero engine attempts, avoiding mpv's 60 s timeout).
            includeETag.withLock { $0 = false }
            holdPropfind.withLock { $0 = false }
            server.clearRequests()
            var directAttempts = 0
            coordinator.scriptedEngineOpen = { _, _ in
                directAttempts += 1
                Issue.record("Direct engine must not start when pre-direct body check proves empty body")
            }
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure before direct open on missing validator (isQuarkFS=\(isQuarkFS))")
            } catch let error as FlayerError {
                #expect(error.category == .network)
                #expect(error.message == DriveFileBodyFailure.title)
                #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: isQuarkFS))
            }
            #expect(directAttempts == 0, "Empty body must fail BEFORE direct engine open, saw \(directAttempts) attempt(s)")
            #expect(server.requests.contains { $0.method == "GET" && $0.header("range") == "bytes=0-3" },
                    "Initial open probe must ask bytes=0-3")
            #expect(server.requests.filter { $0.method == "GET" && $0.header("range") == "bytes=0-" }.count == 2,
                    "Pre-direct body check must retry once on empty body before failing")

            // Path 3 (open:F2): Cache-expected open whose version check hits driveVersionDeadline -> direct fallback.
            // Pre-direct body check must still surface DriveFileBodyFailure BEFORE the engine starts.
            includeETag.withLock { $0 = true }
            holdPropfind.withLock { $0 = true }
            coordinator.driveVersionDeadline = .milliseconds(100)
            server.clearRequests()
            directAttempts = 0
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure before direct open on version deadline (isQuarkFS=\(isQuarkFS))")
            } catch let error as FlayerError {
                #expect(error.category == .network)
                #expect(error.message == DriveFileBodyFailure.title)
                #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: isQuarkFS))
            }
            #expect(directAttempts == 0, "Empty body after version deadline must fail BEFORE direct engine open")
            #expect(server.requests.filter { $0.method == "GET" && $0.header("range") == "bytes=0-" }.count == 2,
                    "Pre-direct body check after deadline must retry once before failing")
            releasePropfind.signal()

            await coordinator.shutdown()
        }
    }

    @Test func preDirectBodyCheckRetriesOnceOnTransientEmptyAnswerAndRecoversWhenSecondAnswerIsHealthy() async throws {
        let dir = try makeTempDir("s12-predirect-retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let announcedSize: Int64 = 65_536
        let healthyBody = Data(repeating: 0x5A, count: Int(announcedSize))

        for isQuarkFS in [false, true] {
            let emptyBodyChecksRemaining = OSAllocatedUnfairLock(initialState: 1)
            let server = try EmptyBodyLoopbackServer { request in
                if request.method == "PROPFIND" {
                    // Omit validators so makeRemoteCacheRoute returns nil and falls back to direct open.
                    return .init(
                        statusLine: "HTTP/1.1 207 Multi-Status",
                        headers: [("Content-Type", "application/xml; charset=utf-8")],
                        body: Self.multistatus([Self.row(href: request.path, size: announcedSize, etag: nil)])
                    )
                }
                if request.header("range") == "bytes=0-3" {
                    return .init(
                        statusLine: "HTTP/1.1 206 Partial Content",
                        headers: [
                            ("Content-Type", "video/x-matroska"),
                            ("Content-Range", "bytes 0-3/\(announcedSize)"),
                            ("Content-Length", "4"),
                            ("Accept-Ranges", "bytes"),
                            ("Connection", "close")
                        ],
                        body: Data(healthyBody.prefix(4))
                    )
                }
                let sendEmpty: Bool = emptyBodyChecksRemaining.withLock { remaining in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                return .init(
                    statusLine: "HTTP/1.1 206 Partial Content",
                    headers: [
                        ("Content-Type", "video/x-matroska"),
                        ("Content-Range", "bytes 0-\(announcedSize - 1)/\(announcedSize)"),
                        ("Content-Length", "\(announcedSize)"),
                        ("Accept-Ranges", "bytes"),
                        ("Connection", "close")
                    ],
                    body: sendEmpty ? Data() : healthyBody
                )
            }
            defer { server.stop() }
            let origin = try await server.start()
            let fileURL = origin.appendingPathComponent("Movies/Flaky.mkv")

            let recordedSleeps = OSAllocatedUnfairLock(initialState: [Duration]())
            let retryPolicy = WebDAVRetryPolicy(sleep: { delay in
                recordedSleeps.withLock { $0.append(delay) }
                try await Task.sleep(for: delay)
            })
            let provider = WebDAVDriveProvider(
                id: isQuarkFS ? "quarkfs" : "webdav:s12-retry",
                displayName: isQuarkFS ? "QuarkFS" : "WebDAV",
                baseURL: { origin },
                retryPolicy: retryPolicy,
                isQuarkFS: isQuarkFS
            )
            let registry = RemoteDriveRegistry()
            registry.setProviders([provider], for: isQuarkFS ? .quarkFS : .webDAV)

            let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache-\(isQuarkFS)", isDirectory: true),
                                         capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
            let coordinator = makeCoordinator(in: dir, cache: cache)
            defer { coordinator.library.close() }
            coordinator.drives = registry

            // Case 1: First pre-direct body check is empty, second is healthy -> retries once (300 ms),
            // then proceeds to the direct engine open with exactly 2 body checks.
            var directAttempts = 0
            var openedURL: URL?
            coordinator.scriptedEngineOpen = { _, media in
                directAttempts += 1
                openedURL = media.url
            }
            try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            #expect(coordinator.remoteCacheRoute == nil)
            #expect(directAttempts == 1, "Healthy second body check must proceed to direct engine open")
            #expect(openedURL == fileURL)
            let recoveryChecks = server.requests.filter { $0.method == "GET" && $0.header("range") == "bytes=0-" }
            #expect(recoveryChecks.count == 2, "Expected exactly 2 body checks on transient empty -> healthy, saw \(recoveryChecks.count)")
            #expect(recordedSleeps.withLock { $0 } == [.milliseconds(300)],
                    "Pre-direct retry must use WebDAVRetryPolicy's 300 ms back-off")
            coordinator.close()

            // Case 2: Both pre-direct body checks are empty -> exact same DriveFileBodyFailure error,
            // zero direct engine attempts, exactly 2 body checks.
            emptyBodyChecksRemaining.withLock { $0 = 10 }
            recordedSleeps.withLock { $0.removeAll() }
            server.clearRequests()
            coordinator.driveResolutionCache = DriveResolutionCache()
            directAttempts = 0
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure when both pre-direct body checks are empty")
            } catch let error as FlayerError {
                #expect(error.category == .network)
                #expect(error.message == DriveFileBodyFailure.title)
                #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: isQuarkFS))
            }
            #expect(directAttempts == 0, "Double empty body check must never start direct engine")
            let failedChecks = server.requests.filter { $0.method == "GET" && $0.header("range") == "bytes=0-" }
            #expect(failedChecks.count == 2, "Expected exactly 2 body checks before failing, saw \(failedChecks.count)")
            #expect(recordedSleeps.withLock { $0 } == [.milliseconds(300)])

            await coordinator.shutdown()
        }
    }

    @Test func preDirectBodyCheckDoesNotMemoizeNotProvenEmptySoPostFailureConfirmStillRuns() async throws {
        let dir = try makeTempDir("s12-predirect-no-memo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let announcedSize: Int64 = 65_536
        let healthyBody = Data(repeating: 0x6B, count: Int(announcedSize))
        let returnEmptyBody = OSAllocatedUnfairLock(initialState: false)

        let server = try EmptyBodyLoopbackServer { request in
            if request.method == "PROPFIND" {
                // No validators -> makeRemoteCacheRoute returns nil -> direct fallback with pre-direct body check.
                return .init(
                    statusLine: "HTTP/1.1 207 Multi-Status",
                    headers: [("Content-Type", "application/xml; charset=utf-8")],
                    body: Self.multistatus([Self.row(href: request.path, size: announcedSize, etag: nil)])
                )
            }
            if request.header("range") == "bytes=0-3" {
                return .init(
                    statusLine: "HTTP/1.1 206 Partial Content",
                    headers: [
                        ("Content-Type", "video/x-matroska"),
                        ("Content-Range", "bytes 0-3/\(announcedSize)"),
                        ("Content-Length", "4"),
                        ("Accept-Ranges", "bytes"),
                        ("Connection", "close")
                    ],
                    body: Data(healthyBody.prefix(4))
                )
            }
            let empty = returnEmptyBody.withLock { $0 }
            return .init(
                statusLine: "HTTP/1.1 206 Partial Content",
                headers: [
                    ("Content-Type", "video/x-matroska"),
                    ("Content-Range", "bytes 0-\(announcedSize - 1)/\(announcedSize)"),
                    ("Content-Length", "\(announcedSize)"),
                    ("Accept-Ranges", "bytes"),
                    ("Connection", "close")
                ],
                body: empty ? Data() : healthyBody
            )
        }
        defer { server.stop() }
        let origin = try await server.start()
        let fileURL = origin.appendingPathComponent("Movies/TurnsEmptyLater.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:s12-nomemo", displayName: "NoMemo", baseURL: origin, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry

        var directAttempts = 0
        coordinator.scriptedEngineOpen = { _, media in
            directAttempts += 1
            #expect(media.url == fileURL)
            // After passing the pre-direct body check, the server starts returning empty bodies when the engine opens.
            returnEmptyBody.withLock { $0 = true }
            throw MPVBackendError.operation("unrecognized file format")
        }

        do {
            try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            Issue.record("Expected post-failure body confirmation to catch the empty body as DriveFileBodyFailure")
        } catch let error as FlayerError {
            #expect(error.category == .network)
            #expect(error.message == DriveFileBodyFailure.title)
            #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: false))
        }
        #expect(directAttempts == 1)
        let bodyChecks = server.requests.filter { $0.method == "GET" && $0.header("range") == "bytes=0-" }
        #expect(bodyChecks.count == 2,
                "Expected 1 pre-direct body check + 1 post-failure confirmation (not skipped by .notProvenEmpty memo), saw \(bodyChecks.count)")
        await coordinator.shutdown()
    }

    // MARK: S13: Sidecar discovery uses host scheduler at background priority; browser listings & transcript reuse untouched

    @Test func sidecarDiscoveryWaitsForBackgroundHostPermitWhileDriveBrowserListingDoesNot() async throws {
        let dir = try makeTempDir("s13-sidecar-scheduler")
        defer { try? FileManager.default.removeItem(at: dir) }

        let scheduler = RemoteCacheHostScheduler()
        let heldPermit = OSAllocatedUnfairLock<RemoteCacheHostScheduler.Permit?>(initialState: nil)
        let propfindServed = AsyncStream<Void>.makeStream()
        let srtBody = Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
        let downloadBlockOrigin = OSAllocatedUnfairLock<String?>(initialState: nil)

        let server = try ConcurrentLoopbackServer { request in
            if request.method == "PROPFIND", request.header("depth") == "1" {
                if request.path == "/dav/Movies/" {
                    // Re-hold the background slot synchronously before the response arrives back to the client
                    // so the subsequent subtitle download must wait in the host scheduler too.
                    propfindServed.continuation.yield(())
                    return .init(
                        status: 207,
                        headers: ["Content-Type": "application/xml; charset=utf-8"],
                        body: Self.multistatus([
                            Self.row(href: "/dav/Movies/", folder: true),
                            Self.row(href: "/dav/Movies/Film.mkv", size: 4096, etag: "\"f1\""),
                            Self.row(href: "/dav/Movies/Film.en.srt", size: Int64(srtBody.count), etag: "\"s1\"")
                        ])
                    )
                }
                return .init(
                    status: 207,
                    headers: ["Content-Type": "application/xml; charset=utf-8"],
                    body: Self.multistatus([
                        Self.row(href: "/dav/", folder: true),
                        Self.row(href: "/dav/Movies/", folder: true)
                    ])
                )
            }
            if request.method == "GET", request.path == "/dav/Movies/Film.en.srt" {
                return .init(status: 200, headers: ["Content-Type": "text/plain"], body: srtBody)
            }
            return .notFound
        }
        defer {
            heldPermit.withLock { $0?.release(); $0 = nil }
            propfindServed.continuation.finish()
            server.stop()
        }
        let origin = try await server.start()
        let originKey = try #require(RemoteCacheHostScheduler.originKey(for: origin))
        downloadBlockOrigin.withLock { $0 = originKey }
        let base = origin.appendingPathComponent("dav")
        let movieURL = base.appendingPathComponent("Movies/Film.mkv")

        let provider = WebDAVDriveProvider(
            id: "webdav:s13", displayName: "S13", baseURL: base, credentials: { nil },
            downloadDirectory: { dir.appendingPathComponent("Downloads", isDirectory: true) }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        // Register an active player on this origin and occupy the single background slot allowed with a player.
        let playerReader = UUID()
        scheduler.register(playerReader, host: originKey)
        defer { scheduler.unregister(playerReader) }
        let initialBgPermit = try await scheduler.acquire(host: originKey, priority: .background)
        heldPermit.withLock { $0 = initialBgPermit }

        var source = MediaSource(url: movieURL, kind: .url)
        source.driveID = "webdav:s13"

        let discoveryTask = Task {
            await DriveSidecarDiscovery.find(source, using: registry, languages: ["en"], hostScheduler: scheduler)
        }

        // Wait until sidecar discovery is parked waiting for a background permit on this origin.
        let waitDeadline = Date().addingTimeInterval(3)
        while scheduler.waiterCount(for: originKey) < 1 && Date() < waitDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.waiterCount(for: originKey) == 1, "Sidecar PROPFIND must park on hostScheduler while background slot is held")
        #expect(server.requests.isEmpty, "Sidecar discovery must not contact server before acquiring background permit")

        // Drive Browser listing (provider.list) MUST NOT wait on hostScheduler!
        let browserEntries = try await provider.list(provider.rootFolder)
        #expect(browserEntries.map(\.name) == ["Movies"])
        #expect(scheduler.waiterCount(for: originKey) == 1, "Sidecar discovery must still be waiting while browser listing ran")

        // Release the background permit: sidecar discovery completes and downloads Film.en.srt.
        heldPermit.withLock { $0?.release(); $0 = nil }
        let discovered = await discoveryTask.value
        #expect(discovered.count == 1)
        #expect(discovered.first?.originalURL == base.appendingPathComponent("Movies/Film.en.srt"))
        DriveSidecarDiscovery.discard(discovered)
        #expect(scheduler.waiterCount(for: originKey) == 0)

        // Prove subtitle download itself also waits for a background permit on hostScheduler.
        server.clearRequests()
        let downloadPermit = try await scheduler.acquire(host: originKey, priority: .background)
        var downloadPermitReleased = false
        defer { if !downloadPermitReleased { downloadPermit.release() } }
        let srtEntry = NetworkShareEntry(url: base.appendingPathComponent("Movies/Film.en.srt"),
                                         name: "Film.en.srt", kind: .subtitle, size: Int64(srtBody.count), modified: nil)
        let downloadTask = Task {
            try await registry.downloadSubtitle(srtEntry, for: source, hostScheduler: scheduler)
        }
        let dlWaitDeadline = Date().addingTimeInterval(3)
        while scheduler.waiterCount(for: originKey) < 1 && Date() < dlWaitDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.waiterCount(for: originKey) == 1, "Sidecar subtitle download must park on hostScheduler")
        #expect(server.requests.isEmpty, "Subtitle download must not contact server before acquiring background permit")
        downloadPermit.release()
        downloadPermitReleased = true
        let downloadedFile = try await downloadTask.value
        #expect(try Data(contentsOf: downloadedFile) == srtBody)
        try? FileManager.default.removeItem(at: downloadedFile.deletingLastPathComponent())
        #expect(scheduler.waiterCount(for: originKey) == 0)

        // Also prove cancellation while parked waiting for a host permit exits cleanly with zero requests.
        server.clearRequests()
        let cancelPermit = try await scheduler.acquire(host: originKey, priority: .background)
        defer { cancelPermit.release() }
        let cancelledTask = Task {
            await DriveSidecarDiscovery.find(source, using: registry, languages: ["en"], hostScheduler: scheduler)
        }
        let cancelWaitDeadline = Date().addingTimeInterval(3)
        while scheduler.waiterCount(for: originKey) < 1 && Date() < cancelWaitDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.waiterCount(for: originKey) == 1)
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult.isEmpty)
        #expect(scheduler.waiterCount(for: originKey) == 0)
        #expect(server.requests.isEmpty)
    }

    @Test func coordinatorPassesCacheHostSchedulerToPostOpenSidecarDiscoveryWithNoFixedDelay() async throws {
        let dir = try makeTempDir("s13-coordinator")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(repeating: 0x2A, count: 4096)
        let sidecarArrived = AsyncStream<Void>.makeStream()

        let server = try ConcurrentLoopbackServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "1" {
                    sidecarArrived.continuation.yield(())
                    return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                                 body: Self.multistatus([Self.row(href: "/dav/Movies/", folder: true)]))
                }
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: "/dav/Movies/Show.mkv", size: Int64(payload.count), etag: "\"s13-v1\"")
                             ]))
            }
            if request.path == "/dav/Movies/Show.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"s13-v1\""], body: payload)
            }
            return .notFound
        }
        defer {
            sidecarArrived.continuation.finish()
            server.stop()
        }
        let origin = try await server.start()
        let originKey = try #require(RemoteCacheHostScheduler.originKey(for: origin))
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Movies/Show.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:s13-coord", displayName: "S13Coord", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let scheduler = try #require(cache.hostScheduler)
        let playerReader = UUID()
        scheduler.register(playerReader, host: originKey)
        defer { scheduler.unregister(playerReader) }
        let bgPermit = try await scheduler.acquire(host: originKey, priority: .background)
        var released = false
        defer { if !released { bgPermit.release() } }

        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry
        coordinator.scriptedEngineOpen = { _, _ in }

        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))

        // Post-open sidecar discovery starts immediately (no 3 s delay) and parks in cache.hostScheduler.
        let parkDeadline = Date().addingTimeInterval(2)
        while scheduler.waiterCount(for: originKey) < 1 && Date() < parkDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.waiterCount(for: originKey) == 1,
                "Post-open sidecar discovery must start immediately and wait on cache.hostScheduler")
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "1" }.isEmpty,
                "Sidecar PROPFIND must not hit server while background permit is held")

        // Releasing the background permit unblocks sidecar discovery immediately.
        bgPermit.release()
        released = true
        var it = sidecarArrived.stream.makeAsyncIterator()
        let arrived = await it.next()
        #expect(arrived != nil)
        await coordinator.shutdown()
    }

    @Test func failingSidecarPROPFINDAndSubtitleDownloadReleaseBackgroundHostPermit() async throws {
        let dir = try makeTempDir("s13-permit-release")
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try ConcurrentLoopbackServer { _ in
            .init(status: 500, headers: ["Content-Type": "text/plain"], body: Data("error".utf8))
        }
        defer { server.stop() }
        let origin = try await server.start()
        let originKey = try #require(RemoteCacheHostScheduler.originKey(for: origin))
        let base = origin.appendingPathComponent("dav")
        let movieURL = base.appendingPathComponent("Movies/Film.mkv")
        let srtURL = base.appendingPathComponent("Movies/Film.en.srt")

        let provider = WebDAVDriveProvider(
            id: "webdav:s13-fail", displayName: "S13Fail", baseURL: base, credentials: { nil },
            downloadDirectory: { dir.appendingPathComponent("Downloads", isDirectory: true) }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let scheduler = RemoteCacheHostScheduler()
        let playerReader = UUID()
        scheduler.register(playerReader, host: originKey)
        defer { scheduler.unregister(playerReader) }

        var source = MediaSource(url: movieURL, kind: .url)
        source.driveID = "webdav:s13-fail"

        // 1. Failing sidecar PROPFIND (HTTP 500) must release its background host permit.
        let discovered = await DriveSidecarDiscovery.find(source, using: registry, languages: ["en"], hostScheduler: scheduler)
        #expect(discovered.isEmpty)
        let permitAfterPropfind = try await scheduler.acquire(host: originKey, priority: .background)
        #expect(scheduler.waiterCount(for: originKey) == 0)
        permitAfterPropfind.release()

        // 2. Failing subtitle download (HTTP 500) must release its background host permit.
        let srtEntry = NetworkShareEntry(url: srtURL, name: "Film.en.srt", kind: .subtitle, size: 32, modified: nil)
        do {
            _ = try await registry.downloadSubtitle(srtEntry, for: source, hostScheduler: scheduler)
            Issue.record("Expected HTTP 500 subtitle download to throw")
        } catch {}
        let permitAfterDownload = try await scheduler.acquire(host: originKey, priority: .background)
        #expect(scheduler.waiterCount(for: originKey) == 0)
        permitAfterDownload.release()
    }

    @Test func cachedTranscriptReuseDoesNotWaitBehindHeldSidecarBackgroundPermit() async throws {
        guard FileManager.default.fileExists(atPath: "/opt/homebrew/lib/libmpv.dylib")
                || FileManager.default.fileExists(atPath: "/usr/local/lib/libmpv.dylib") else { return }
        let dir = try makeTempDir("s13-cached-transcript")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a valid 0.5 s silent 16 kHz mono PCM WAV in memory (no ffmpeg dependency).
        let dataBytes = 16_000
        var wav = Data()
        func put<T: FixedWidthInteger>(_ n: T) {
            var v = n.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8); put(UInt32(36 + dataBytes))
        wav.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(16_000)); put(UInt32(32_000)); put(UInt16(2)); put(UInt16(16))
        wav.append(contentsOf: "data".utf8); put(UInt32(dataBytes))
        wav.append(Data(count: dataBytes))
        let payload = wav

        let sidecarArrived = AsyncStream<Void>.makeStream()
        let server = try ConcurrentLoopbackServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "1" {
                    sidecarArrived.continuation.yield(())
                    return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                                 body: Self.multistatus([Self.row(href: "/dav/Movies/", folder: true)]))
                }
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: "/dav/Movies/Clip.wav", size: Int64(payload.count), etag: "\"tr-v1\"")
                             ]))
            }
            if request.path == "/dav/Movies/Clip.wav" {
                return .init(status: 200, headers: ["Content-Type": "audio/wav", "ETag": "\"tr-v1\""], body: payload)
            }
            return .notFound
        }
        defer {
            sidecarArrived.continuation.finish()
            server.stop()
        }
        let origin = try await server.start()
        let originKey = try #require(RemoteCacheHostScheduler.originKey(for: origin))
        let base = origin.appendingPathComponent("dav")
        let fileURL = base.appendingPathComponent("Movies/Clip.wav")

        let provider = WebDAVDriveProvider(id: "webdav:s13-tr", displayName: "S13TR", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        // Seed a cached transcript matching this drive file's version identity.
        let transcriptCache = FlayerTranscriptCache(directory: dir.appendingPathComponent("Transcripts", isDirectory: true))
        let srtFile = dir.appendingPathComponent("cached.srt")
        try Data("1\n00:00:00,000 --> 00:00:00,500\nCached transcript line\n".utf8).write(to: srtFile)
        let identity = try #require(TranscriptIdentity.drive(fileURL, version: .init(size: Int64(payload.count), etag: "\"tr-v1\"", modified: nil)))
        let variant = TranscriptVariant(engine: .apple, options: .init(spokenLanguage: "en"))
        _ = try transcriptCache.publish(identity: identity, variant: variant, transcript: srtFile, translation: nil,
                                        lineCount: 1, detectedLanguage: "en", translatedLineCount: nil,
                                        generation: transcriptCache.generation)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: 1024, minimumFreeSpace: 1024)
        let scheduler = try #require(cache.hostScheduler)
        let playerReader = UUID()
        scheduler.register(playerReader, host: originKey)
        defer { scheduler.unregister(playerReader) }
        let bgPermit = try await scheduler.acquire(host: originKey, priority: .background)
        var released = false
        defer { if !released { bgPermit.release() } }

        let coordinator = makeCoordinator(in: dir, cache: cache, persistHistory: true)
        defer { coordinator.library.close() }
        coordinator.drives = registry
        coordinator.transcriptCache = transcriptCache
        coordinator.configuration.autoReuseTranscripts = true

        try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))

        // While the background permit is STILL held (sidecar discovery parked with 0 Depth-1 PROPFINDs),
        // the cached transcript must attach to mpv without waiting behind the background host slot.
        let deadline = Date().addingTimeInterval(3)
        while (!coordinator.model.tracks.contains(where: { $0.id.kind == .subtitle }) || scheduler.waiterCount(for: originKey) < 1)
                && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(coordinator.model.tracks.contains(where: { $0.id.kind == .subtitle }),
                "Cached transcript reuse must attach immediately while sidecar discovery waits on background permit")
        #expect(scheduler.waiterCount(for: originKey) == 1)
        #expect(server.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "1" }.isEmpty)

        bgPermit.release()
        released = true
        var it = sidecarArrived.stream.makeAsyncIterator()
        #expect(await it.next() != nil)
        await coordinator.shutdown()
    }

    // MARK: Item 11 / N17: Seek-bar preview thumbnail gate (first/last block, 1% margin, full-cache bypass)

    @Test func thumbnailGateRespectsFirstLastBlockOnePercentMarginAndFullCache() {
        let total: Int64 = 100_000
        let duration = 100.0

        // Missing first block -> always false.
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 50, duration: duration, coveredRanges: [1_000..<total], totalLength: total))
        // Missing last block -> always false.
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 0.5, duration: duration, coveredRanges: [0..<99_000], totalLength: total))
        // Empty / invalid inputs -> false.
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 0, duration: duration, coveredRanges: [], totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: -1, duration: duration, coveredRanges: [0..<total], totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: .nan, duration: duration, coveredRanges: [0..<total], totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 10, duration: duration, coveredRanges: [0..<total], totalLength: nil))

        // First block (0..1%), middle cached stretch (40..50%), and last block (99..100%).
        // The 1% inward safety margin applies ONLY to range edges that border a gap
        // (edges at offset 0 and at totalLength border no gap and get no margin):
        // - 0..1% shrinks only on the upper gap edge -> [0%, 0%]: 0.0 is true, 0.5 is false.
        // - 40..50% borders gaps on both sides -> [41%, 49%]: 40.9 and 49.1 are false; 41.0, 45.0, 49.0 are true.
        // - 99..100% shrinks only on the lower gap edge -> [100%, 100%]: 99.5 is false, 100.0 is true.
        let partial: [Range<Int64>] = [0..<1_000, 40_000..<50_000, 99_000..<100_000]
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 0.0, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 0.5, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 40.0, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 40.9, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 41.0, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 45.0, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 49.0, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 49.1, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 50.0, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 99.5, duration: duration, coveredRanges: partial, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 100.0, duration: duration, coveredRanges: partial, totalLength: total))
        // Wider head range (0..10%): lower edge at 0 gets no margin, upper gap edge shrinks 1% -> [0%, 9%].
        let headCached: [Range<Int64>] = [0..<10_000, 99_000..<100_000]
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 0.0, duration: duration, coveredRanges: headCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 0.5, duration: duration, coveredRanges: headCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 0.9, duration: duration, coveredRanges: headCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 1.0, duration: duration, coveredRanges: headCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 5.0, duration: duration, coveredRanges: headCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 9.0, duration: duration, coveredRanges: headCached, totalLength: total))
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 9.1, duration: duration, coveredRanges: headCached, totalLength: total))
        // Wider tail range (90..100%): lower gap edge shrinks 1%, upper edge at totalLength gets no margin -> [91%, 100%].
        let tailCached: [Range<Int64>] = [0..<1_000, 90_000..<100_000]
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 90.9, duration: duration, coveredRanges: tailCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 91.0, duration: duration, coveredRanges: tailCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 99.5, duration: duration, coveredRanges: tailCached, totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 100.0, duration: duration, coveredRanges: tailCached, totalLength: total))
        // Missing duration on a partially cached file -> false.
        #expect(!RemoteCacheItemStatus.allowsThumbnail(at: 45.0, duration: nil, coveredRanges: partial, totalLength: total))

        // Fully cached file is NEVER filtered (even at 0%/100%, without duration, or across touching ranges).
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 0.0, duration: duration, coveredRanges: [0..<total], totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 100.0, duration: duration, coveredRanges: [0..<total], totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 45.0, duration: nil, coveredRanges: [0..<total], totalLength: total))
        #expect(RemoteCacheItemStatus.allowsThumbnail(at: 25.0, duration: duration, coveredRanges: [0..<50_000, 50_000..<total], totalLength: total))
    }

    @Test func coordinatorThumbnailSkipsGeneratorWhenFirstOrLastBlockMissingOrPositionOutsideMarginAndAllowsFullCache() async throws {
        let dir = try makeTempDir("n17-thumb-gate")
        defer { try? FileManager.default.removeItem(at: dir) }
        let blockSize = 1024
        let totalBytes = 100 * blockSize // 100 blocks: 1 block = 1% of the file
        let payload = Data((0..<totalBytes).map { UInt8($0 & 0xFF) })

        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                             body: Self.multistatus([
                                 Self.row(href: request.path, size: Int64(payload.count), etag: "\"thumb-\(request.path)\"")
                             ]))
            }
            if request.path.hasPrefix("/dav/") {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"thumb-\(request.path)\""], body: payload)
            }
            return .notFound
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav")
        let fileA = base.appendingPathComponent("FilmA.mkv")
        let fileB = base.appendingPathComponent("FilmB.mkv")

        let provider = WebDAVDriveProvider(id: "webdav:n17", displayName: "N17", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 4 * 1024 * 1024, blockSize: Int64(blockSize), minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, cache: cache)
        defer { coordinator.library.close() }
        coordinator.drives = registry

        let generatorCalls = OSAllocatedUnfairLock(initialState: 0)
        coordinator.thumbnails = PlaybackThumbnailService(generate: { _, _, _ in
            generatorCalls.withLock { $0 += 1 }
            let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return ctx.makeImage()
        })
        coordinator.scriptedEngineOpen = { _, _ in }

        // 1. Open FilmA with only block 0 cached (last block missing): generator must NOT be invoked.
        try await coordinator.open(.init(source: .url(fileA), autoplay: false, enginePreference: .mpv))
        let routeA = try #require(coordinator.remoteCacheRoute)
        coordinator.model.duration = 100.0
        #expect(await routeA.cache.prefetch(0..<Int64(blockSize), for: routeA.identity))
        #expect(await coordinator.thumbnail(at: 0.5, maxPixelWidth: 160) == nil)
        #expect(generatorCalls.withLock { $0 } == 0, "Missing last block must return nil without invoking PlaybackThumbnailService")

        // 2. Open FilmB with only the last block cached (first block missing): generator must NOT be invoked.
        try await coordinator.open(.init(source: .url(fileB), autoplay: false, enginePreference: .mpv))
        let routeB = try #require(coordinator.remoteCacheRoute)
        coordinator.model.duration = 100.0
        #expect(await routeB.cache.prefetch(Int64(99 * blockSize)..<Int64(totalBytes), for: routeB.identity))
        #expect(await coordinator.thumbnail(at: 99.5, maxPixelWidth: 160) == nil)
        #expect(generatorCalls.withLock { $0 } == 0, "Missing first block must return nil without invoking PlaybackThumbnailService")

        // 3. Add first block + middle stretch (blocks 40..49 = 40%..50%) to FilmB:
        //    inward 1% safety margin permits only [41%, 49%]; edges (40.5%, 49.5%) and gaps skip generator.
        #expect(await routeB.cache.prefetch(0..<Int64(blockSize), for: routeB.identity))
        #expect(await routeB.cache.prefetch(Int64(40 * blockSize)..<Int64(50 * blockSize), for: routeB.identity))

        #expect(await coordinator.thumbnail(at: 25.0, maxPixelWidth: 160) == nil)
        #expect(generatorCalls.withLock { $0 } == 0, "Uncached gap must skip PlaybackThumbnailService")

        #expect(await coordinator.thumbnail(at: 40.5, maxPixelWidth: 160) == nil)
        #expect(generatorCalls.withLock { $0 } == 0, "Position within 1% of lower covered edge must skip generator")

        #expect(await coordinator.thumbnail(at: 41.2, maxPixelWidth: 160) != nil)
        #expect(generatorCalls.withLock { $0 } == 1, "Position >= 1% inside lower edge must invoke generator")

        #expect(await coordinator.thumbnail(at: 45.0, maxPixelWidth: 160) != nil)
        #expect(generatorCalls.withLock { $0 } == 2)

        #expect(await coordinator.thumbnail(at: 48.8, maxPixelWidth: 160) != nil)
        #expect(generatorCalls.withLock { $0 } == 3, "Position >= 1% inside upper edge must invoke generator")

        #expect(await coordinator.thumbnail(at: 49.5, maxPixelWidth: 160) == nil)
        #expect(generatorCalls.withLock { $0 } == 3, "Position within 1% of upper covered edge must skip generator")

        // 4. Fully cache FilmB and clear duration: a fully cached file is NEVER filtered.
        #expect(await routeB.cache.prefetch(0..<Int64(totalBytes), for: routeB.identity))
        coordinator.model.duration = nil
        #expect(await coordinator.thumbnail(at: 25.0, maxPixelWidth: 160) != nil)
        #expect(generatorCalls.withLock { $0 } == 4, "Fully cached file must never be filtered")

        await coordinator.shutdown()
    }
}

/// URLProtocol stub that delivers response headers immediately and holds the body open indefinitely.
private final class BodyHoldURLProtocol: URLProtocol {
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) -> HTTPURLResponse)?
    private static let lock = NSLock()

    static func configuration(handler: @escaping @Sendable (URLRequest) -> HTTPURLResponse) -> URLSessionConfiguration {
        lock.withLock { self.handler = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BodyHoldURLProtocol.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let makeResponse = Self.lock.withLock { Self.handler }
        guard let response = makeResponse?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Intentionally never sends data or urlProtocolDidFinishLoading: tests must cancel on headers.
    }

    override func stopLoading() {}
}

/// Raw loopback HTTP/1.1 server that writes arbitrary status/headers and immediately closes (for empty-body tests).
private final class EmptyBodyLoopbackServer: @unchecked Sendable {
    struct RawResponse: Sendable {
        let statusLine: String
        let headers: [(String, String)]
        let body: Data
    }

    private let queue = DispatchQueue(label: "flayer.tests.empty-body-loopback")
    private let workerQueue = DispatchQueue(label: "flayer.tests.empty-body-loopback.worker", attributes: .concurrent)
    private let lock = NSLock()
    private let route: @Sendable (LoopbackHTTPServer.Request) -> RawResponse
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recorded: [LoopbackHTTPServer.Request] = []
    private var stopped = false

    init(route: @escaping @Sendable (LoopbackHTTPServer.Request) -> RawResponse) throws {
        self.route = route
    }

    deinit { stop() }

    var requests: [LoopbackHTTPServer.Request] { lock.withLock { recorded } }
    func clearRequests() { lock.withLock { recorded.removeAll() } }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            self?.accept(connection)
        }
        let abort = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if abort { created.cancel(); throw CancellationError() }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener; listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections[ObjectIdentifier(connection)] = connection }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .failed = state { self.lock.withLock { _ = self.connections.removeValue(forKey: ObjectIdentifier(connection)) } }
            if case .cancelled = state { self.lock.withLock { _ = self.connections.removeValue(forKey: ObjectIdentifier(connection)) } }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let (request, _) = LoopbackHTTPServer.parseWithRemainder(data) {
                self.lock.withLock { self.recorded.append(request) }
                self.workerQueue.async { [weak self] in
                    guard let self else { connection.cancel(); return }
                    let response = self.route(request)
                    var wire = response.statusLine + "\r\n"
                    for (k, v) in response.headers { wire += "\(k): \(v)\r\n" }
                    if !response.body.isEmpty, !response.headers.contains(where: { $0.0.lowercased() == "content-length" }) {
                        wire += "Content-Length: \(response.body.count)\r\n"
                    }
                    wire += "\r\n"
                    var payload = Data(wire.utf8)
                    payload.append(response.body)
                    connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
            } else if error != nil || complete || data.count > 1024 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: data)
            }
        }
    }
}

/// Loopback HTTP/1.1 server that dispatches each request handler on a concurrent queue so tests can
/// intentionally hold one request (e.g. a probe GET) while another request (e.g. Depth-0 PROPFIND) arrives.
private final class ConcurrentLoopbackServer: @unchecked Sendable {
    private let listenQueue = DispatchQueue(label: "flayer.tests.concurrent-loopback.listen")
    private let workerQueue = DispatchQueue(label: "flayer.tests.concurrent-loopback.worker", attributes: .concurrent)
    private let lock = NSLock()
    private let route: LoopbackHTTPServer.Route
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recorded: [LoopbackHTTPServer.Request] = []
    private var stopped = false

    init(route: @escaping LoopbackHTTPServer.Route) throws {
        self.route = route
    }

    deinit { stop() }

    var requests: [LoopbackHTTPServer.Request] { lock.withLock { recorded } }

    func clearRequests() { lock.withLock { recorded.removeAll() } }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: listenQueue) { [weak self] connection in
            self?.accept(connection)
        }
        let abort = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if abort { created.cancel(); throw CancellationError() }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener; listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections[ObjectIdentifier(connection)] = connection }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .failed = state { self.lock.withLock { _ = self.connections.removeValue(forKey: ObjectIdentifier(connection)) } }
            if case .cancelled = state { self.lock.withLock { _ = self.connections.removeValue(forKey: ObjectIdentifier(connection)) } }
        }
        connection.start(queue: listenQueue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let (request, _) = LoopbackHTTPServer.parseWithRemainder(data) {
                self.lock.withLock { self.recorded.append(request) }
                self.workerQueue.async { [weak self] in
                    guard let self else { connection.cancel(); return }
                    let response = self.route(request)
                    self.send(response, to: request, on: connection)
                }
            } else if error != nil || complete || data.count > 1024 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: data)
            }
        }
    }

    private func send(_ response: LoopbackHTTPServer.Response, to request: LoopbackHTTPServer.Request, on connection: NWConnection) {
        var status = response.status
        var headers = response.headers
        var body = response.body
        if status == 200, request.method == "GET", let range = request.header("range"),
           let slice = LoopbackHTTPServer.byteRange(range, length: body.count) {
            status = 206
            headers["Content-Range"] = "bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(body.count)"
            body = Data(body[slice])
        }
        headers["Content-Length"] = "\(body.count)"
        headers["Accept-Ranges"] = "bytes"
        headers["Connection"] = "close"
        let reason: String = switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 207: "Multi-Status"
        case 404: "Not Found"
        default: "Status"
        }
        var wire = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers { wire += "\(k): \(v)\r\n" }
        wire += "\r\n"
        var payload = Data(wire.utf8)
        if request.method != "HEAD" { payload.append(body) }
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
