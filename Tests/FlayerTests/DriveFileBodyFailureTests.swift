import Darwin
import Dispatch
import Foundation
import Network
import os
import Testing
@testable import Flayer

@MainActor
@Suite("Drive file body failure", .serialized, .timeLimit(.minutes(1)))
struct DriveFileBodyFailureTests {
    private static let expectedTitle = "网盘没有送来这个文件的数据"
    private static let expectedQuarkFSDetail =
        "QuarkFS 返回了文件信息，但收到的数据不足以播放。请查看 QuarkFS 运行记录，并在夸克官方应用中确认此文件能否下载。"
    private static let expectedGenericDetail = "服务器回了文件信息，但没有送来数据。"

    private static let silentWAV: Data = {
        let samples = 8_000
        var result = Data()
        func put<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
        }
        result.append(contentsOf: "RIFF".utf8); put(UInt32(36 + samples * 2))
        result.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(8_000)); put(UInt32(16_000)); put(UInt16(2)); put(UInt16(16))
        result.append(contentsOf: "data".utf8); put(UInt32(samples * 2))
        result.append(Data(count: samples * 2))
        return result
    }()

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flayer-t19-body-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func withCoordinator(cache: RemoteMediaCache? = nil,
                                 _ body: (PlaybackCoordinator, URL) async throws -> Void) async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = TemporaryDefaults.make()
        let config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let coordinator = PlaybackCoordinator(configuration: config,
                                              playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"),
                                                                      defaults: defaults),
                                              library: library, commandDefaults: defaults,
                                              installsCommandRuntime: false)
        coordinator.remoteCache = cache
        coordinator.transcriptCache = FlayerTranscriptCache(
            directory: dir.appendingPathComponent("Transcripts", isDirectory: true),
            translationDirectory: dir.appendingPathComponent("Translated", isDirectory: true),
            writesLegacyCache: { false }
        )
        defer { library.close() }
        do { try await body(coordinator, dir) }
        catch {
            await coordinator.waitForRemoteCacheReleases()
            await coordinator.shutdown()
            throw error
        }
        await coordinator.waitForRemoteCacheReleases()
        await coordinator.shutdown()
    }

    private func makeFakeExtractorScript(in directory: URL) throws -> URL {
        let script = directory.appendingPathComponent("fake-ffmpeg.sh")
        let content = """
        #!/bin/sh
        url=""
        out=""
        while [ $# -gt 0 ]; do
          if [ "$1" = "-i" ]; then
            shift
            url="$1"
          fi
          out="$1"
          shift
        done
        tmp="$out.body"
        /usr/bin/curl -sS -f --max-time 5 "$url" -o "$tmp"
        rc=$?
        size=0
        if [ -f "$tmp" ]; then
          size=$(wc -c < "$tmp" | tr -d ' ')
        fi
        if [ "$rc" -ne 0 ] || [ "$size" -lt 16 ]; then
          rm -f "$tmp"
          echo "Invalid data found when processing input" >&2
          exit 1
        fi
        mv "$tmp" "$out"
        exit 0
        """
        try Data(content.utf8).write(to: script)
        chmod(script.path, 0o700)
        return script
    }

    private func assertBodyFailure(_ error: Error, isQuarkFS: Bool, quarkFSVersion: String? = nil, forbiddenSubstrings: [String] = []) {
        guard let flayer = error as? FlayerError else {
            Issue.record("Expected FlayerError, got \(error)")
            return
        }
        #expect(flayer.category == .network)
        #expect(flayer.message == Self.expectedTitle)
        let expectedDetail = isQuarkFS ? Self.expectedQuarkFSDetail : Self.expectedGenericDetail
        #expect(flayer.detail == expectedDetail, "Body diagnostics must not infer the cause from version \(quarkFSVersion ?? "unknown")")
        #expect(flayer.recoveries == [.retry])
        let combined = flayer.message + "\n" + (flayer.detail ?? "")
        #expect(!combined.lowercased().contains("unrecognized file format"))
        #expect(!combined.contains("127.0.0.1"))
        #expect(!combined.contains("http://"))
        #expect(!combined.contains("https://"))
        #expect(!combined.contains("Authorization"))
        for secret in forbiddenSubstrings {
            #expect(!combined.contains(secret))
        }
    }

    nonisolated private static func propfindBody(path: String, size: Int64, etag: String = "\"v1\"") -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>\(path)</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype/>
                <D:getcontentlength>\(size)</D:getcontentlength>
                <D:getetag>\(etag)</D:getetag>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """.utf8)
    }

    private func readURLOnce(_ url: URL) async throws -> Data {
        let response = try await RemoteCacheWiringTests.read(url, range: nil)
        guard (200...299).contains(response.status), response.body.count >= 4 else {
            throw MPVBackendError.operation("unrecognized file format")
        }
        return response.body
    }

    // MARK: 1. Named constant, texts, minimumPrefix, and endedEarly boundaries

    @Test func firstByteTimeoutConstantTextsAndEndedEarlyBoundaries() throws {
        #expect(DriveFileBodyFailure.firstByteTimeout == 8)
        #expect(DriveFileBodyFailure.confirmRequestTimeout == 5)

        let quarkError = DriveFileBodyFailure(isQuarkFS: true).flayerError
        assertBodyFailure(quarkError, isQuarkFS: true)
        #expect(DriveFileBodyFailure.isBodyFailure(quarkError))

        for oldVer: String? in ["1.1.2", "1.1.9", nil, "garbage"] {
            let err = DriveFileBodyFailure(isQuarkFS: true, quarkFSVersion: oldVer).flayerError
            assertBodyFailure(err, isQuarkFS: true, quarkFSVersion: oldVer)
            #expect(DriveFileBodyFailure.isBodyFailure(err))
            #expect(err.detail?.contains("23018") == false)
            #expect(err.detail?.contains("1.2.0") == false)
        }
        for newVer in ["1.2.0", "1.2.1", "2.0", "1.2.0-beta"] {
            let err = DriveFileBodyFailure(isQuarkFS: true, quarkFSVersion: newVer).flayerError
            assertBodyFailure(err, isQuarkFS: true, quarkFSVersion: newVer)
            #expect(DriveFileBodyFailure.isBodyFailure(err))
            #expect(err.detail == Self.expectedQuarkFSDetail)
            #expect(err.detail?.contains("23018") == false)
        }

        let genericError = DriveFileBodyFailure(isQuarkFS: false).flayerError
        assertBodyFailure(genericError, isQuarkFS: false)
        #expect(DriveFileBodyFailure.isBodyFailure(genericError))
        #expect(!DriveFileBodyFailure.isBodyFailure(FlayerError(category: .network, message: "other")))

        let url = try #require(URL(string: "http://127.0.0.1:1/file.mkv"))
        let full206 = try #require(HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "658272852", "Content-Range": "bytes 0-658272851/658272852"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: full206) == 4)

        let rangeOnly206 = try #require(HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 0-999/1000"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: rangeOnly206) == 4)

        let tiny200 = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "2"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: tiny200) == 2)

        let zero200 = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "0"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: zero200) == 0)

        let noContent204 = try #require(HTTPURLResponse(
            url: url, statusCode: 204, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "100"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: noContent204) == 0)

        let gzip200 = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "100", "Content-Encoding": "gzip"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: gzip200) == 1)

        let notFound = try #require(HTTPURLResponse(
            url: url, statusCode: 404, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "100"]
        ))
        #expect(DriveFileBodyFailure.minimumPrefix(in: notFound) == 0)

        // endedEarly: only when received < required and connection ended/lost.
        #expect(DriveFileBodyFailure.endedEarly(received: 0, required: 4, error: URLError(.networkConnectionLost)))
        #expect(DriveFileBodyFailure.endedEarly(received: 1, required: 4, error: URLError(.networkConnectionLost)))
        #expect(DriveFileBodyFailure.endedEarly(received: 0, required: 4, error: nil))
        #expect(!DriveFileBodyFailure.endedEarly(received: 4, required: 4, error: URLError(.networkConnectionLost)))
        #expect(!DriveFileBodyFailure.endedEarly(received: 1_048_576, required: 4, error: URLError(.networkConnectionLost)))
        #expect(!DriveFileBodyFailure.endedEarly(received: 0, required: 0, error: URLError(.networkConnectionLost)))
        #expect(!DriveFileBodyFailure.endedEarly(received: 0, required: 4, error: URLError(.timedOut)))
        #expect(!DriveFileBodyFailure.endedEarly(received: 0, required: 4, error: URLError(.cancelled)))
    }

    // MARK: 2. Direct-origin QuarkFS (1.1.2 & 1.1.3) empty body across cache on, cache off, diagnostic log on, both engines

    @Test func quarkFSEmptyBodyFailsWithQuarkFSWordingAcrossPathsAndKeepsCredentialChecks() async throws {
        let announcedSize: Int64 = 658_272_852
        let server = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: announcedSize))
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "video/x-matroska"),
                             ("Content-Range", "bytes 0-\(announcedSize - 1)/\(announcedSize)"),
                             ("Content-Length", "\(announcedSize)"),
                             ("ETag", "\"v1\""),
                             ("Accept-Ranges", "bytes"),
                             ("Connection", "close")
                         ],
                         body: Data(),
                         closeImmediatelyAfterBody: true)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let port = try #require(origin.port)
        try #require(port != QuarkFSBridge.defaultPort)

        // QuarkFS 1.1.2 (no credentials) — exercises cache ON, cache OFF, diagnostic log ON, mpv & AVFoundation.
        let legacyWorld = try BodyFailureQuarkWorld(port: port, version: "1.1.2", withCredentials: false)
        let legacyRegistry = RemoteDriveRegistry()
        legacyRegistry.setProviders([legacyWorld.provider()], for: .quarkFS)
        let fileURL = origin.appendingPathComponent("Movies/Huge.mkv")

        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)

        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = legacyRegistry
            var cacheOpenAttempts = 0
            coordinator.scriptedEngineOpen = { engine, media in
                cacheOpenAttempts += 1
                #expect(RemoteCacheRouting.isCacheAddress(media.url), "Cache-expected open must reach the cache route, not direct")
                do {
                    _ = try await self.readURLOnce(media.url)
                } catch {
                    if engine == .avfoundation {
                        throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法打开此媒体"),
                                          recoveries: [.switchEngine(.mpv)])
                    }
                    throw MPVBackendError.operation("unrecognized file format")
                }
            }

            // Cache ON + mpv: probe skips body wait (S12); cache stream detects empty body with no direct fallback.
            cacheOpenAttempts = 0
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected failure")
            } catch {
                assertBodyFailure(error, isQuarkFS: true)
            }
            #expect(cacheOpenAttempts == 1, "Empty body through cache must not fall back to direct")

            // Cache ON + AVFoundation
            cacheOpenAttempts = 0
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .avfoundation))
                Issue.record("Expected failure")
            } catch {
                assertBodyFailure(error, isQuarkFS: true)
            }
            #expect(cacheOpenAttempts == 1, "Empty body through cache must not fall back to direct")

            // Diagnostic log ON and Cache OFF: probe still waits for body bytes and fails before engine starts.
            coordinator.scriptedEngineOpen = { _, _ in
                Issue.record("Engine must not start after direct-origin empty-body failure")
            }

            // Diagnostic log ON (cache skipped) + mpv
            coordinator.diagnosticLogEnabled = { true }
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected failure")
            } catch {
                assertBodyFailure(error, isQuarkFS: true)
            }
            coordinator.diagnosticLogEnabled = nil

            // Cache OFF + mpv & AVFoundation
            coordinator.remoteCache = nil
            for engine in [FlayerEngineKind.mpv, .avfoundation] {
                do {
                    try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
                    Issue.record("Expected failure")
                } catch {
                    assertBodyFailure(error, isQuarkFS: true)
                }
            }
        }
        #expect(await cache.usage() == 0)
        #expect(await cache.entryCount() == 0)

        // QuarkFS 1.1.3+ (request-time credentials checked & listener verified).
        let modernWorld = try BodyFailureQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let modernRegistry = RemoteDriveRegistry()
        modernRegistry.setProviders([modernWorld.provider()], for: .quarkFS)
        server.clearRequests()

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = modernRegistry
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected failure")
            } catch {
                assertBodyFailure(error, isQuarkFS: true, forbiddenSubstrings: [modernWorld.password, "quarkuser"])
            }
            let sentAuth = server.requests.compactMap { $0.headers["authorization"] }
            #expect(!sentAuth.isEmpty && sentAuth.allSatisfy { $0.hasPrefix("Basic ") })

            // Takeover by another process on the same port must still be refused before any request is sent.
            server.clearRequests()
            modernWorld.setListeners([.init(pid: 9991, path: "/usr/local/bin/stranger", loopbackOnly: true)])
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected listener-takeover refusal")
            } catch let error as FlayerError {
                #expect(error.category != .decoderFailure)
                #expect(!DriveFileBodyFailure.isBodyFailure(error))
            }
            #expect(server.requests.isEmpty, "stranger listener must never receive QuarkFS credentials")
        }

        // A failed transfer does not identify a provider refusal, including on modern versions.
        let v120World = try BodyFailureQuarkWorld(port: port, version: "1.2.0", withCredentials: true)
        let v120Registry = RemoteDriveRegistry()
        v120Registry.setProviders([v120World.provider()], for: .quarkFS)
        server.clearRequests()

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = v120Registry
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected failure")
            } catch {
                assertBodyFailure(error, isQuarkFS: true, quarkFSVersion: "1.2.0", forbiddenSubstrings: [v120World.password, "quarkuser", "23018"])
            }
        }
    }

    @Test func quarkFSScopedForbiddenIsNotEmptyOrSizeCode() async throws {
        let server = try RawLoopbackBodyServer { request in
            if request.path == "/redirect" {
                return .init(statusLine: "HTTP/1.1 302 Found", headers: [("Location", "/forbidden")], body: Data())
            }
            if request.path == "/login" {
                return .init(statusLine: "HTTP/1.1 401 Unauthorized", headers: [], body: Data())
            }
            return .init(statusLine: "HTTP/1.1 403 Forbidden", headers: [], body: Data())
        }
        defer { server.stop() }
        let origin = try await server.start()
        let port = try #require(origin.port)
        let world = try BodyFailureQuarkWorld(port: port, version: "2.0.0", withCredentials: true)
        let provider = world.provider()
        let file = MediaSource(url: origin.appendingPathComponent("forbidden"), kind: .url)
        for wait in [false, true] {
            server.clearRequests()
            do {
                _ = try await provider.resolveForOpen(file, knownFile: true, waitForBody: wait)
                Issue.record("A forbidden GET must not resolve")
            } catch let error as FlayerError {
                #expect(error.category == .permissionDenied && error.recoveries.isEmpty)
                #expect(error.detail == "QuarkFS WebDAV GET · HTTP 403")
                #expect(error.message.contains("QuarkFS") && !error.message.contains("密码"))
                #expect(!error.message.contains("23018") && !error.message.contains(world.password))
                #expect(!DriveFileBodyFailure.isBodyFailure(error))
                #expect(provider.issue(for: error)?.message == error.message)
            }
            #expect(Self.getCount(server) == 1)
        }

        // HTTP 401 still takes the login path. An anonymous or redirected response is not
        // evidence of a refusal by the authenticated drive at the stable address.
        let legacy = try BodyFailureQuarkWorld(port: port, version: "1.1.2", withCredentials: false)
        for (drive, path, expected) in [(provider, "login", 401), (provider, "redirect", 403),
                                         (legacy.provider(), "forbidden", 403)] {
            do {
                _ = try await drive.resolveForOpen(.init(url: origin.appendingPathComponent(path), kind: .url), knownFile: true)
                Issue.record("Expected failure")
            } catch let error as FlayerError {
                #expect(error == WebDAVClient.error(forStatus: expected, context: .file))
            }
        }
        // Confirmation remains advisory for arbitrary WebDAV, legacy, redirects and login errors.
        for (path, quark, auth) in [("forbidden", false, true), ("forbidden", true, false),
                                    ("redirect", true, true), ("login", true, true)] {
            try await DriveFileBodyFailure.confirmBody(for: .init(url: origin.appendingPathComponent(path), kind: .url),
                isQuarkFS: quark, proxy: nil, quarkFSReadScope: { $0 == origin.appendingPathComponent(path) },
                authorize: { _ in auth ? "Basic Zml4dHVyZQ==" : nil })
        }
    }

    @Test func quarkFSRefusalBelongsOnlyToTheAuthenticatedOriginalRead() async throws {
        // These requests are values only: no connection to the non-loopback URL below.
        let remote = try #require(URL(string: "https://example.invalid/file"))
        var request = URLRequest(url: remote)
        request.setValue("Basic Zml4dHVyZQ==", forHTTPHeaderField: "Authorization")
        #expect(QuarkFSBridge.readRefusal(for: request, status: 403) == nil)
        request.url = URL(string: "http://127.0.0.1:14141/file")
        for method in ["HEAD", "PROPFIND"] {
            request.httpMethod = method
            #expect(QuarkFSBridge.readRefusal(for: request, status: 403) == nil)
        }
        request.httpMethod = "GET"
        for status in [200, 206, 401, 404, 410, 416, 429, 503] {
            #expect(QuarkFSBridge.readRefusal(for: request, status: status) == nil)
        }

        let fixture = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 403 Forbidden", headers: [], body: Data())
        }
        defer { fixture.stop() }
        let origin = try await fixture.start()
        let file = MediaSource(url: origin.appendingPathComponent("file"), kind: .url)
        // Pre-resolved delivery path and previously supplied credentials are not a verified fresh read.
        try await DriveFileBodyFailure.confirmBody(for: file, isQuarkFS: true, proxy: nil,
            quarkFSReadScope: { $0 == origin.appendingPathComponent("other") }, authorize: { _ in "Basic Zml4dHVyZQ==" })
        var stale = file
        stale.headers = ["Authorization": "Basic Zml4dHVyZQ=="]
        try await DriveFileBodyFailure.confirmBody(for: stale, isQuarkFS: true, proxy: nil, quarkFSReadScope: { $0 == file.url })
        #expect(Self.getCount(fixture) == 2)
    }

    @Test func quarkFSConfirmedForbiddenStopsEngineAndCacheFallback() async throws {
        let body = Self.silentWAV
        for cacheEnabled in [false, true] {
            let transfers = OSAllocatedUnfairLock(initialState: 0)
            let fixture = try RawLoopbackBodyServer { request in
                if request.method == "PROPFIND" {
                    return .init(statusLine: "HTTP/1.1 207 Multi-Status", headers: [("Content-Type", "application/xml")],
                                 body: Self.propfindBody(path: request.path, size: Int64(body.count)))
                }
                if request.headers["range"] == "bytes=0-3" {
                    return .init(statusLine: "HTTP/1.1 206 Partial Content",
                                 headers: [("Content-Type", "video/mp4"), ("Accept-Ranges", "bytes"), ("Content-Range", "bytes 0-3/\(body.count)"), ("ETag", "\"v1\"")],
                                 body: body.prefix(4))
                }
                if cacheEnabled && transfers.withLock({ $0 += 1; return $0 }) == 1 {
                    return .init(statusLine: "HTTP/1.1 206 Partial Content",
                                 headers: [("Content-Type", "video/mp4"), ("Accept-Ranges", "bytes"), ("Content-Range", "bytes 0-\(body.count - 1)/\(body.count)"),
                                           ("Content-Length", "\(body.count)"), ("ETag", "\"v1\""),
                                           ("Connection", "close")], body: Data(), closeImmediatelyAfterBody: true)
                }
                return .init(statusLine: "HTTP/1.1 403 Forbidden", headers: [], body: Data())
            }
            defer { fixture.stop() }
            let origin = try await fixture.start()
            let world = try BodyFailureQuarkWorld(port: try #require(origin.port), version: "2.0.0", withCredentials: true)
            let registry = RemoteDriveRegistry()
            registry.setProviders([world.provider()], for: .quarkFS)
            let directory = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let cache = RemoteMediaCache(root: directory, enabled: true)
            try await withCoordinator(cache: cacheEnabled ? cache : nil) { coordinator, _ in
                coordinator.drives = registry
                coordinator.forceAutomaticAVFoundationForTesting = true
                var attempts = 0
                coordinator.scriptedEngineOpen = { engine, media in
                    attempts += 1
                    #expect(engine == .avfoundation)
                    #expect(RemoteCacheRouting.isCacheAddress(media.url) == cacheEnabled)
                    if RemoteCacheRouting.isCacheAddress(media.url) { _ = try await self.readURLOnce(media.url) }
                    throw FlayerError(category: .decoderFailure, message: "fixture")
                }
                do {
                    try await coordinator.open(.init(source: .url(origin.appendingPathComponent("Movie.mp4")), autoplay: false))
                    Issue.record("Expected a refusal")
                } catch let error as FlayerError {
                    #expect(error.category == .permissionDenied)
                    #expect(error.detail == "QuarkFS WebDAV GET · HTTP 403")
                    #expect(!error.message.contains("23018") && error.recoveries.isEmpty)
                }
                #expect(attempts == 1, "A confirmed refusal must not start another engine or direct fallback")
            }
            let reads = fixture.requests.filter { $0.method == "GET" }.map { $0.headers["range"] ?? "-" }
            #expect(reads.count == (cacheEnabled ? 3 : 2), "GET ranges: \(reads)")
            #expect(await cache.usage() == 0)
        }
    }

    @Test func quarkFSNameAloneCannotStopOrdinaryWebDAVEngineFallback() async throws {
        let fixture = try RawLoopbackBodyServer { request in
            if request.headers["range"] == "bytes=0-3" {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [("Content-Type", "video/mp4"), ("Content-Range", "bytes 0-3/128")],
                             body: Data([1, 2, 3, 4]))
            }
            return .init(statusLine: "HTTP/1.1 403 Forbidden", headers: [], body: Data())
        }
        defer { fixture.stop() }
        let origin = try await fixture.start()
        let registry = RemoteDriveRegistry()
        let ordinary = WebDAVDriveProvider(id: "quarkfs", displayName: "Unrelated", baseURL: { origin },
            requestCredentials: { _ in .init(username: "fixture", password: "unrelated") })
        registry.setProviders([ordinary], for: .webDAV)
        try await withCoordinator { coordinator, _ in
            coordinator.drives = registry
            coordinator.forceAutomaticAVFoundationForTesting = true
            var engines: [FlayerEngineKind] = []
            coordinator.scriptedEngineOpen = { engine, _ in
                engines.append(engine)
                if engine == .avfoundation { throw FlayerError(category: .decoderFailure, message: "fixture") }
            }
            try await coordinator.open(.init(source: .url(origin.appendingPathComponent("Movie.mp4")), autoplay: false))
            #expect(engines == [.avfoundation, .mpv])
            #expect(Self.getCount(fixture) == 2)
        }
    }

    @Test func quarkFSFirstCacheRangeRefusalDoesNotRefreshOrPoisonAReopen() async throws {
        let body = Self.silentWAV
        // A normal WebDAV provider deliberately uses the same id, address shape and auth scheme.
        // Deny at GET 2 (actual Range), 3 (renewal probe) or 4 (renewed Range).
        let cases: [(quark: Bool, status: Int, deniedAt: Int?)] = [
            (true, 403, 2), (true, 401, 3), (true, 401, 4),
            (true, 401, nil), (true, 410, nil), (false, 403, nil)
        ]
        for (quark, status, deniedAt) in cases {
            let requests = OSAllocatedUnfairLock(initialState: 0)
            let fixture = try RawLoopbackBodyServer { request in
                if request.method == "PROPFIND" {
                    return .init(statusLine: "HTTP/1.1 207 Multi-Status", headers: [("Content-Type", "application/xml")],
                                 body: Self.propfindBody(path: request.path, size: Int64(body.count)))
                }
                let probe = request.headers["range"] == "bytes=0-3"
                let attempt = requests.withLock { $0 += 1; return $0 }
                if attempt == 2 || attempt == deniedAt {
                    return .init(statusLine: "HTTP/1.1 \(attempt == 2 ? status : 403) Denied", headers: [], body: Data())
                }
                let length = probe ? 4 : body.count
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [("Content-Type", "video/mp4"), ("Accept-Ranges", "bytes"),
                                       ("Content-Range", "bytes 0-\(length - 1)/\(body.count)"), ("ETag", "\"v1\"")],
                             body: body.prefix(length))
            }
            defer { fixture.stop() }
            let origin = try await fixture.start()
            let world = try BodyFailureQuarkWorld(port: try #require(origin.port), version: "2.0.0", withCredentials: true)
            let registry = RemoteDriveRegistry()
            let ordinary = WebDAVDriveProvider(id: "quarkfs", displayName: "Unrelated", baseURL: { origin },
                requestCredentials: { _ in .init(username: "fixture", password: "unrelated") })
            registry.setProviders([quark ? world.provider() : ordinary], for: quark ? .quarkFS : .webDAV)
            let directory = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let cache = RemoteMediaCache(root: directory, enabled: true)
            try await withCoordinator(cache: cache) { coordinator, _ in
                coordinator.drives = registry
                coordinator.forceAutomaticAVFoundationForTesting = true
                var engines: [FlayerEngineKind] = []
                var expectRefusal = deniedAt != nil
                coordinator.scriptedEngineOpen = { engine, media in
                    engines.append(engine)
                    #expect(RemoteCacheRouting.isCacheAddress(media.url))
                    if expectRefusal {
                        // Simulate a second engine read of the same loopback registration.
                        for _ in 0..<2 {
                            let retry = try? await self.readURLOnce(media.url)
                            #expect(retry == nil)
                        }
                        throw FlayerError(category: .decoderFailure, message: "fixture")
                    }
                    let bytes = try await self.readURLOnce(media.url)
                    #expect(bytes == body)
                }
                let file = origin.appendingPathComponent("Movie.mp4")
                if let deniedAt {
                    do {
                        try await coordinator.open(.init(source: .url(file), autoplay: false))
                        Issue.record("A confirmed cache GET 403 must not refresh the drive or switch engine")
                    } catch let error as FlayerError {
                        #expect(error.category == .permissionDenied && error.detail == "QuarkFS WebDAV GET · HTTP 403")
                        #expect(error.recoveries.isEmpty && !error.message.contains("23018"))
                    }
                    #expect(engines == [.avfoundation])
                    let ranges = fixture.requests.filter { $0.method == "GET" }.map { $0.headers["range"] ?? "-" }
                    #expect(ranges.count == deniedAt, "Stop on the exact refusal, including repeated reads")
                    #expect(ranges.first == "bytes=0-3" && ranges.dropFirst().first != "bytes=0-3")
                    if deniedAt >= 3 { #expect(ranges.dropFirst(2).first == "bytes=0-3") }
                    #expect(await cache.usage() == 0)
                    await coordinator.waitForRemoteCacheReleases()
                    engines.removeAll()
                    expectRefusal = false
                }
                try await coordinator.open(.init(source: .url(file), autoplay: false))
                #expect(engines == [.avfoundation])
                let expected = deniedAt.map { $0 + 2 } ?? 4
                #expect(Self.getCount(fixture) == expected, "A new open or the one legitimate renewal should succeed")
            }
        }
    }

    @Test func quarkFSNoDataIsBoundedAndNotASizeVerdict() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let server = try RawLoopbackBodyServer { request in
            let hit = count.withLock { $0 += 1; return $0 }
            if hit == 3 { return .init(statusLine: "HTTP/1.1 503 Service Unavailable", headers: [], body: Data()) }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [("Content-Type", "video/mp4"), ("Accept-Ranges", "bytes"), ("Content-Range", "bytes 0-3/9000000000"), ("Content-Length", "4"), ("Connection", "close")],
                         body: hit < 3 ? Data() : Data([0x1A, 0x45, 0xDF, 0xA3]), closeImmediatelyAfterBody: true)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let world = try BodyFailureQuarkWorld(port: try #require(origin.port), version: "2.0.0", withCredentials: true)
        let provider = world.provider()
        let file = MediaSource(url: origin.appendingPathComponent("Movie.mkv"), kind: .url)
        do {
            _ = try await provider.resolveForOpen(file, knownFile: true)
            Issue.record("Expected early EOF")
        } catch {
            assertBodyFailure(error, isQuarkFS: true, quarkFSVersion: "2.0.0",
                              forbiddenSubstrings: ["23018", "1.2.0", world.password])
        }
        #expect(Self.getCount(server) == 2)
        let resolved = try await provider.resolveForOpen(file, knownFile: true)
        #expect(resolved.url == file.url)
        #expect(Self.getCount(server) == 4, "A temporary 503 should still retry and accept a valid 206")
    }

    @Test func quarkFSVersionIsReadLazilyOnlyWhenBodyFailureBuilds() async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let server = try RawLoopbackBodyServer { request in
            if request.path == "/dav/ok.mkv" {
                let body = Data([0x1A, 0x45, 0xDF, 0xA3, 0x01, 0x02, 0x03, 0x04])
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [("Content-Type", "video/x-matroska"),
                                       ("Content-Range", "bytes 0-7/8"),
                                       ("Content-Length", "8"),
                                       ("Connection", "close")],
                             body: body)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [("Content-Type", "video/x-matroska"),
                                   ("Content-Range", "bytes 0-1048575/1048576"),
                                   ("Content-Length", "1048576"),
                                   ("Connection", "close")],
                         body: Data())
        }
        defer { server.stop() }
        let origin = try await server.start()
        let base = origin.appendingPathComponent("dav/", isDirectory: true)
        let provider = WebDAVDriveProvider(
            id: "quarkfs", displayName: "QuarkFS", baseURL: { base },
            requestCredentials: { _ in nil },
            availability: { .ready },
            isQuarkFS: true,
            quarkFSVersion: {
                calls.withLock { $0 += 1 }
                return "1.2.0"
            },
            firstByteTimeout: 2
        )
        // Healthy resolve must NOT call quarkFSVersion at all.
        _ = try await provider.resolve(MediaSource(url: base.appendingPathComponent("ok.mkv"), kind: .url, title: "ok"))
        #expect(calls.withLock { $0 } == 0, "healthy resolve must not touch quarkFSVersion")

        // Keep the lazy provider version contract without using it to diagnose an upstream limit.
        do {
            _ = try await provider.resolve(MediaSource(url: base.appendingPathComponent("empty.mkv"), kind: .url, title: "empty"))
            Issue.record("Expected body failure")
        } catch {
            assertBodyFailure(error, isQuarkFS: true, quarkFSVersion: "1.2.0", forbiddenSubstrings: ["23018"])
            #expect(calls.withLock { $0 } == 1, "body failure calls quarkFSVersion once lazily")
        }
    }

    // MARK: 3. Cross-origin redirect (PikPak / WebDAV) & cache route ON, cache OFF, diagnostic log ON, mpv & AVFoundation

    @Test func crossOriginDeliveryEmptyBodyFailsOnEveryPathAndWritesNothingToCache() async throws {
        let announcedSize: Int64 = 1024 * 1024
        let delivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/x-matroska"),
                      ("Content-Range", "bytes 0-\(announcedSize - 1)/\(announcedSize)"),
                      ("Content-Length", "\(announcedSize)"),
                      ("ETag", "\"cdn-v1\""),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { delivery.stop() }
        let deliveryOrigin = try await delivery.start()
        let deliveryURL = deliveryOrigin.appendingPathComponent("signed/secret-token-xyz/movie.mkv")

        let dav = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: announcedSize))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", deliveryURL.absoluteString), ("Content-Length", "0")],
                         body: Data())
        }
        defer { dav.stop() }
        let davOrigin = try await dav.start()

        let pikpakProvider = WebDAVDriveProvider(
            id: "webdav:pikpak", displayName: "PikPak",
            baseURL: davOrigin, credentials: { nil }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([pikpakProvider], for: .webDAV)
        let stableURL = davOrigin.appendingPathComponent("Movies/Film.mkv")

        // 3a. Cache ON (both mpv and AVFoundation lines through coordinator's seam)
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)

        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = registry
            var openAttempts = 0
            coordinator.scriptedEngineOpen = { engine, media in
                openAttempts += 1
                #expect(RemoteCacheRouting.isCacheAddress(media.url), "Cache route must be active on attempt \(openAttempts)")
                do {
                    _ = try await self.readURLOnce(media.url)
                } catch {
                    if engine == .avfoundation {
                        throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法打开此媒体"),
                                          recoveries: [.switchEngine(.mpv)])
                    }
                    throw MPVBackendError.operation("unrecognized file format")
                }
            }

            // mpv line through cache route
            openAttempts = 0
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected body failure on mpv + cache ON")
            } catch {
                assertBodyFailure(error, isQuarkFS: false, forbiddenSubstrings: ["secret-token-xyz"])
            }
            #expect(openAttempts == 1, "Empty body through cache must not fall back to a second direct start")

            // AVFoundation line through cache route
            openAttempts = 0
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .avfoundation))
                Issue.record("Expected body failure on AVFoundation + cache ON")
            } catch {
                assertBodyFailure(error, isQuarkFS: false, forbiddenSubstrings: ["secret-token-xyz"])
            }
            #expect(openAttempts == 1)
        }
        #expect(await cache.usage() == 0)
        #expect(await cache.entryCount() == 0)
        let cacheFiles = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        #expect(cacheFiles.filter { !$0.hasPrefix(".") }.isEmpty, "Nothing written to disk cache: \(cacheFiles)")

        // 3b. Cache OFF (mpv line, AVFoundation line, AND real headless mpv)
        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = registry
            var openAttempts = 0
            coordinator.scriptedEngineOpen = { engine, media in
                openAttempts += 1
                #expect(media.url == deliveryURL)
                do {
                    _ = try await self.readURLOnce(media.url)
                } catch {
                    if engine == .avfoundation {
                        throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法打开此媒体"),
                                          recoveries: [.switchEngine(.mpv)])
                    }
                    throw MPVBackendError.operation("unrecognized file format")
                }
            }
            for engine in [FlayerEngineKind.mpv, .avfoundation] {
                openAttempts = 0
                do {
                    try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: engine))
                    Issue.record("Expected body failure with cache OFF on \(engine)")
                } catch {
                    assertBodyFailure(error, isQuarkFS: false, forbiddenSubstrings: ["secret-token-xyz"])
                }
                #expect(openAttempts == 1)
            }

            // Real headless mpv with cache OFF: libmpv fails with "unrecognized file format" and coordinator replaces it.
            coordinator.scriptedEngineOpen = nil
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected body failure from real headless mpv")
            } catch {
                assertBodyFailure(error, isQuarkFS: false, forbiddenSubstrings: ["secret-token-xyz"])
            }
        }

        // 3c. Real headless mpv WITH cache ON (cross-origin delivery empty body)
        let mpvCacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: mpvCacheDir) }
        let mpvCache = RemoteMediaCache(root: mpvCacheDir, enabled: true)
        try await withCoordinator(cache: mpvCache) { coordinator, _ in
            coordinator.drives = registry
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected body failure from real headless mpv with cache ON")
            } catch {
                assertBodyFailure(error, isQuarkFS: false, forbiddenSubstrings: ["secret-token-xyz"])
            }
        }
        #expect(await mpvCache.usage() == 0)
        #expect(await mpvCache.entryCount() == 0)

        // 3d. Diagnostic log ON (cache skipped) with anonymous direct-delivery stub
        let diagCacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: diagCacheDir) }
        let diagCache = RemoteMediaCache(root: diagCacheDir, enabled: true)
        try await withCoordinator(cache: diagCache) { coordinator, _ in
            coordinator.drives = registry
            coordinator.diagnosticLogEnabled = { true }
            coordinator.scriptedEngineOpen = { _, media in
                #expect(!RemoteCacheRouting.isCacheAddress(media.url), "Diagnostic log must skip cache route")
                throw MPVBackendError.operation("unrecognized file format")
            }
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected body failure with diagnostic log ON")
            } catch {
                assertBodyFailure(error, isQuarkFS: false, forbiddenSubstrings: ["secret-token-xyz"])
            }
        }
        #expect(await diagCache.usage() == 0)
        #expect(await diagCache.entryCount() == 0)
    }

    // MARK: 4. Transcription extract (direct origin, cache route ON, direct relay, pipeline step, non-drive unchanged)

    @Test func transcriptionExtractReportsDriveBodyFailureAcrossDirectOriginCacheAndRelay() async throws {
        let announcedSize: Int64 = 512 * 1024
        let server = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: announcedSize))
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "video/x-matroska"),
                             ("Content-Range", "bytes 0-\(announcedSize - 1)/\(announcedSize)"),
                             ("Content-Length", "\(announcedSize)"),
                             ("ETag", "\"tr-v1\""),
                             ("Accept-Ranges", "bytes"),
                             ("Connection", "close")
                         ],
                         body: Data(),
                         closeImmediatelyAfterBody: true)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let port = try #require(origin.port)
        try #require(port != QuarkFSBridge.defaultPort)

        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeFFmpeg = try makeFakeExtractorScript(in: dir)

        // 4a. Direct-origin QuarkFS through coordinator.transcriptionSource + TranscriptionPipeline
        let world = try BodyFailureQuarkWorld(port: port, version: "1.1.2", withCredentials: false)
        let quarkRegistry = RemoteDriveRegistry()
        quarkRegistry.setProviders([world.provider()], for: .quarkFS)
        let quarkURL = origin.appendingPathComponent("Movies/Talk.mkv")

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = quarkRegistry
            var stable = MediaSource(url: quarkURL, kind: .url)
            stable.driveID = "quarkfs"
            coordinator.adoptOpenedItemForTesting(stable)
            let input = try coordinator.transcriptionInput()
            do {
                _ = try await coordinator.transcriptionSource(for: input)
                Issue.record("Expected QuarkFS body failure from transcriptionSource")
            } catch {
                assertBodyFailure(error, isQuarkFS: true)
                let pipeline = TranscriptionPipeline(options: .init(translates: true, separatesAudioExtraction: true))
                let run = pipeline.start(options: .init(translates: true, separatesAudioExtraction: true),
                                         dependencies: .init(
                                             transcribe: { _ in throw error },
                                             cancelTranscription: {},
                                             writeTranscript: { _ in throw CancellationError() },
                                             loadTranscript: { _, _ in },
                                             translate: { _, _ in throw CancellationError() }
                                         ))
                await run.value
                #expect(pipeline.state.failedStep == .extractAudio)
                #expect(pipeline.message?.contains(Self.expectedTitle) == true)
                #expect(pipeline.message?.contains(Self.expectedQuarkFSDetail) == true)
            }
        }

        // 4b. AudioExtractor through cache route (cross-origin / cached drive file)
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        let identity = RemoteCacheIdentity.drive(id: "webdav:pikpak", path: origin.appendingPathComponent("Movies/Talk.mkv").absoluteString,
                                                 totalLength: announcedSize, validator: .declared("etag:\"tr-v1\""))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: quarkURL),
                                               options: .init(cacheOnly: false, priority: .background, persistent: true))
        var driveSource = MediaSource(url: quarkURL, kind: .url)
        driveSource.driveID = "webdav:pikpak"
        let wav1 = dir.appendingPathComponent("01-cached.wav")
        server.clearRequests()
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: driveSource, to: wav1, duration: 10,
                cacheRoute: RemoteCacheRelayRoute(cache: cache, descriptor: descriptor),
                driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
            )
            Issue.record("Expected generic body failure from cached AudioExtractor")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }
        #expect(await cache.usage() == 0)
        #expect(await cache.entryCount() == 0)

        // 4c. AudioExtractor direct via LoopbackAudioRelay (cache OFF) for drive file vs non-drive file
        let wav2 = dir.appendingPathComponent("02-direct.wav")
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: driveSource, to: wav2, duration: 10,
                cacheRoute: nil, driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
            )
            Issue.record("Expected generic body failure from direct LoopbackAudioRelay AudioExtractor")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }

        let plainSource = MediaSource(url: quarkURL, kind: .url)
        let wav3 = dir.appendingPathComponent("03-plain.wav")
        await #expect(throws: AudioExtractionError.network) {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(from: plainSource, to: wav3, duration: 10)
        }
    }

    // MARK: 5. Slow server (headers, wait longer than bound, then data) behaves as today

    @Test func slowServerPastFirstByteBoundThenDataProceedsAsToday() async throws {
        let payload = Self.silentWAV

        // 5a. Confirms a slow server that delays past the injected bound (0.15 s) still delivers
        // data normally (note: CFNetwork delays didReceive response until the first byte arrives,
        // so 5b below is the proof that the firstByteTimeout timer releases an open connection).
        let hitsA = OSAllocatedUnfairLock(initialState: 0)
        let slowBeforeFirstByte = try RawLoopbackBodyServer { _ in
            let hit = hitsA.withLock { $0 += 1; return $0 }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("Content-Type", "audio/wav"),
                             ("Accept-Ranges", "bytes"),
                             ("Connection", "close")
                         ],
                         body: payload,
                         delayBodySeconds: hit == 1 ? 0.35 : 0)
        }
        defer { slowBeforeFirstByte.stop() }
        let originA = try await slowBeforeFirstByte.start()
        let providerA = WebDAVDriveProvider(
            id: "webdav:slow-a", displayName: "Slow DAV A",
            baseURL: { originA }, isQuarkFS: false, firstByteTimeout: 0.15
        )
        let stableA = MediaSource(url: originA.appendingPathComponent("Movies/SlowA.wav"), kind: .url)
        let resolvedA = try await providerA.resolve(stableA)
        #expect(resolvedA.url == stableA.url)
        #expect(try await readURLOnce(resolvedA.url) == payload)

        // 5b. Server sends headers + first byte immediately, then holds remaining bytes past the bound (0.15 s)
        // behind a gate: WebDAVProbe's firstByteTimeout timer fires and proceeds as today without waiting for gate.
        let releaseRemainder = DispatchSemaphore(value: 0)
        let hitsB = OSAllocatedUnfairLock(initialState: 0)
        let slowMidPrefix = try RawLoopbackBodyServer { _ in
            let hit = hitsB.withLock { $0 += 1; return $0 }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("Content-Type", "audio/wav"),
                             ("Accept-Ranges", "bytes"),
                             ("Connection", "close")
                         ],
                         body: payload,
                         initialBodyPrefixCount: hit == 1 ? 1 : nil,
                         delayBodyGate: hit == 1 ? releaseRemainder : nil)
        }
        defer {
            releaseRemainder.signal()
            slowMidPrefix.stop()
        }
        let originB = try await slowMidPrefix.start()
        let providerB = WebDAVDriveProvider(
            id: "webdav:slow-b", displayName: "Slow DAV B",
            baseURL: { originB }, isQuarkFS: false, firstByteTimeout: 0.15
        )
        let stableB = MediaSource(url: originB.appendingPathComponent("Movies/SlowB.wav"), kind: .url)
        let started = ProcessInfo.processInfo.systemUptime
        let resolvedB = try await providerB.resolve(stableB)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(resolvedB.url == stableB.url)
        #expect(elapsed < 2.0, "firstByteTimeout bound must release resolve promptly while connection stays open")
        releaseRemainder.signal()
        #expect(try await readURLOnce(resolvedB.url) == payload)
    }

    // MARK: 6. One-byte-then-close (pinned failure) vs mid-stream drop after prefix (NOT body failure)

    @Test func oneByteThenCloseFailsAsBodyFailureWhileMidStreamDropAfterPrefixDoesNot() async throws {
        let totalLength = 65_536
        let oneByteServer = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: Int64(totalLength)))
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "video/x-matroska"),
                             ("Content-Range", "bytes 0-\(totalLength - 1)/\(totalLength)"),
                             ("Content-Length", "\(totalLength)"),
                             ("ETag", "\"one-byte\""),
                             ("Connection", "close")
                         ],
                         body: Data([0x1A]),
                         closeImmediatelyAfterBody: true)
        }
        defer { oneByteServer.stop() }
        let oneByteOrigin = try await oneByteServer.start()
        let oneByteURL = oneByteOrigin.appendingPathComponent("Movies/OneByte.mkv")

        // 6a. Direct WebDAV resolve: 1 byte < 4-byte minimumPrefix -> fails with DriveFileBodyFailure.
        let davProvider = WebDAVDriveProvider(id: "webdav:onebyte", displayName: "OneByte", baseURL: oneByteOrigin, credentials: { nil })
        do {
            _ = try await davProvider.resolve(MediaSource(url: oneByteURL, kind: .url))
            Issue.record("Expected 1-byte-then-close to fail with DriveFileBodyFailure")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }

        // 6b. Cache route (.live() transport): 1 byte < 4 -> .endedEarly, bodyEndedEarly == true, nothing cached.
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        let identity = RemoteCacheIdentity.drive(id: "webdav:onebyte", path: oneByteURL.absoluteString,
                                                 totalLength: Int64(totalLength), validator: .declared("etag:\"one-byte\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(identity: identity, upstream: .init(url: oneByteURL))))
        _ = try? await readURLOnce(local)
        #expect(await cache.bodyEndedEarly(for: local) == true)
        await cache.release(local)
        #expect(await cache.usage() == 0)
        #expect(await cache.entryCount() == 0)

        // 6c. LoopbackAudioRelay: 1 byte < 4 -> relay.bodyEndedEarly == true.
        let relay = try LoopbackAudioRelay(upstream: oneByteURL, headers: [:])
        defer { relay.close() }
        let relayEndpoint = try await relay.start()
        _ = try? await readURLOnce(relayEndpoint)
        #expect(relay.bodyEndedEarly == true)

        // 6d. Mid-stream drop AFTER prefix (8 KB delivered of 64 KB, then connection closes) MUST NOT be reported as DriveFileBodyFailure!
        let midDropServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/x-matroska"),
                      ("Content-Range", "bytes 0-\(totalLength - 1)/\(totalLength)"),
                      ("Content-Length", "\(totalLength)"),
                      ("ETag", "\"mid-drop\""),
                      ("Connection", "close")
                  ],
                  body: Data(repeating: 0x42, count: 8_192),
                  closeImmediatelyAfterBody: true,
                  splitCloseAfterBody: true)
        }
        defer { midDropServer.stop() }
        let midDropOrigin = try await midDropServer.start()
        let midDropURL = midDropOrigin.appendingPathComponent("Movies/MidDrop.mkv")

        // Direct transport must produce .upstream, NOT .endedEarly.
        let transport = RemoteCacheHTTPTransport.live()
        let exchange = try await transport.open(.init(url: midDropURL), method: "GET", range: "bytes=0-\(totalLength - 1)")
        var caughtTransportError: RemoteCacheFetchError?
        do {
            while try await exchange.next() != nil {}
        } catch let error as RemoteCacheFetchError {
            caughtTransportError = error
        }
        #expect(caughtTransportError == .upstream, "Mid-stream drop after 8 KB must be .upstream, not .endedEarly")

        // Cache route must NOT flag bodyEndedEarly.
        let midIdentity = RemoteCacheIdentity.drive(id: "webdav:middrop", path: midDropURL.absoluteString,
                                                    totalLength: Int64(totalLength), validator: .declared("etag:\"mid-drop\""))
        let midLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(identity: midIdentity, upstream: .init(url: midDropURL))))
        _ = try? await readURLOnce(midLocal)
        #expect(await cache.bodyEndedEarly(for: midLocal) == false)
        await cache.release(midLocal)

        // LoopbackAudioRelay must NOT flag bodyEndedEarly after 8 KB.
        let midRelay = try LoopbackAudioRelay(upstream: midDropURL, headers: [:])
        defer { midRelay.close() }
        let midRelayEndpoint = try await midRelay.start()
        _ = try? await readURLOnce(midRelayEndpoint)
        #expect(midRelay.bodyEndedEarly == false)

        // Coordinator direct open after mid-stream drop must preserve engine error, NOT DriveFileBodyFailure.
        let midProvider = WebDAVDriveProvider(id: "webdav:middrop", displayName: "MidDrop", baseURL: midDropOrigin, credentials: { nil })
        let midRegistry = RemoteDriveRegistry()
        midRegistry.setProviders([midProvider], for: .webDAV)
        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = midRegistry
            coordinator.scriptedEngineOpen = { _, _ in
                throw FlayerError(category: .decoderFailure, message: "corrupt mid-stream")
            }
            do {
                try await coordinator.open(.init(source: .url(midDropURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected original failure")
            } catch let error as FlayerError {
                #expect(!DriveFileBodyFailure.isBodyFailure(error))
                #expect(error.category == .decoderFailure && error.message == "corrupt mid-stream")
            }
        }
    }

    // MARK: 7. Healthy server pays no extra requests (exact request list asserted)

    @Test func healthyDriveSendsExactRequestsWithNoExtraProbe() async throws {
        let payload = Self.silentWAV
        let server = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: Int64(payload.count)))
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("Content-Type", "audio/wav"),
                             ("ETag", "\"healthy-v1\""),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let fileURL = origin.appendingPathComponent("Movies/Healthy.wav")

        let provider = WebDAVDriveProvider(id: "webdav:healthy", displayName: "Healthy", baseURL: origin, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        // 7a. Resolve alone: exactly 1 GET with Range: bytes=0-3 (no HEAD, no second GET).
        server.clearRequests()
        let resolved = try await provider.resolve(MediaSource(url: fileURL, kind: .url))
        #expect(resolved.url == fileURL)
        #expect(server.requests.map { "\($0.method) \($0.path) \($0.headers["range"] ?? "-")" }
                == ["GET /Movies/Healthy.wav bytes=0-3"])

        // 7b. Coordinator open with cache OFF: exactly 1 resolve GET + 1 engine GET for the file.
        server.clearRequests()
        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = registry
            coordinator.scriptedEngineOpen = { _, media in
                let bytes = try await self.readURLOnce(media.url)
                #expect(bytes == payload)
            }
            try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        }
        #expect(server.requests.filter { $0.path == "/Movies/Healthy.wav" }.map { "\($0.method) \($0.path) \($0.headers["range"] ?? "-")" } == [
            "GET /Movies/Healthy.wav bytes=0-3",
            "GET /Movies/Healthy.wav -"
        ])

        // 7c. Coordinator open with cache ON: exactly 1 resolve GET (bytes=0-3) and 1 PROPFIND depth 0 (in parallel),
        // then 1 open-ended cache streaming run GET (bytes=0-) for the file.
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        server.clearRequests()
        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = registry
            coordinator.scriptedEngineOpen = { _, media in
                #expect(RemoteCacheRouting.isCacheAddress(media.url))
                let bytes = try await self.readURLOnce(media.url)
                #expect(bytes == payload)
            }
            try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
        }
        let cacheOnRequests = server.requests
            .filter { $0.path == "/Movies/Healthy.wav" }
            .map { "\($0.method) \($0.path) \($0.headers["range"] ?? "-")" }
        #expect(cacheOnRequests.count == 3)
        #expect(Set(cacheOnRequests.prefix(2)) == [
            "GET /Movies/Healthy.wav bytes=0-3",
            "PROPFIND /Movies/Healthy.wav -"
        ])
        #expect(cacheOnRequests.last == "GET /Movies/Healthy.wav bytes=0-")

        // 7d. Cross-origin redirect healthy drive: resolve touches ONLY the origin (0 delivery requests during resolve).
        let cdn = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 200 OK",
                  headers: [("Content-Length", "\(payload.count)"), ("Content-Type", "audio/wav")],
                  body: payload)
        }
        defer { cdn.stop() }
        let cdnOrigin = try await cdn.start()
        let cdnURL = cdnOrigin.appendingPathComponent("cdn/Healthy.wav")

        let redirector = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 302 Found",
                  headers: [("Location", cdnURL.absoluteString), ("Content-Length", "0")],
                  body: Data())
        }
        defer { redirector.stop() }
        let redirectOrigin = try await redirector.start()
        let redirectProvider = WebDAVDriveProvider(id: "webdav:redirect-healthy", displayName: "Redir",
                                                   baseURL: redirectOrigin, credentials: { nil })
        let redirected = try await redirectProvider.resolve(MediaSource(url: redirectOrigin.appendingPathComponent("Healthy.wav"), kind: .url))
        #expect(redirected.url == cdnURL)
        #expect(redirector.requests.map { "\($0.method) \($0.path) \($0.headers["range"] ?? "-")" }
                == ["GET /Healthy.wav bytes=0-3"])
        #expect(cdn.requests.isEmpty, "Healthy cross-origin redirect must not issue an extra GET to the delivery origin")
    }

    // MARK: 8. F1: Single transient reset recovers on resolve probe and cache route; always-empty request counts pinned

    @Test func transientFirstResponseResetRecoversOnResolveProbeAndCacheRoute() async throws {
        let payload = Self.silentWAV
        let fastRetry = WebDAVRetryPolicy(sleep: { _ in })

        // 8a. Direct-origin resolve probe: 1st GET closes after 206 headers, 2nd GET is healthy -> open succeeds.
        let probeHits = OSAllocatedUnfairLock(initialState: 0)
        let flakyOrigin = try RawLoopbackBodyServer { request in
            let hit = probeHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "audio/wav"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { flakyOrigin.stop() }
        let flakyURL = (try await flakyOrigin.start()).appendingPathComponent("Movies/Flaky.wav")
        let flakyProvider = WebDAVDriveProvider(
            id: "webdav:flaky", displayName: "Flaky",
            baseURL: flakyURL.deletingLastPathComponent().deletingLastPathComponent(),
            credentials: { nil }, retryPolicy: fastRetry
        )
        let flakyRegistry = RemoteDriveRegistry()
        flakyRegistry.setProviders([flakyProvider], for: .webDAV)

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = flakyRegistry
            coordinator.scriptedEngineOpen = { _, media in
                let bytes = try await self.readURLOnce(media.url)
                #expect(bytes == payload)
            }
            try await coordinator.open(.init(source: .url(flakyURL), autoplay: false, enginePreference: .mpv))
        }
        #expect(flakyOrigin.requests.filter { $0.path == "/Movies/Flaky.wav" }.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET bytes=0-3",
            "GET bytes=0-3",
            "GET -"
        ], "Resolve probe must retry a single transient empty reset once and then succeed")

        // 8b. Always-empty direct-origin drive: resolveForOpen retries once (2 GET bytes=0-3 total) and ends in one error.
        let emptyServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/x-matroska"),
                      ("Content-Range", "bytes 0-65535/65536"),
                      ("Content-Length", "65536"),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { emptyServer.stop() }
        let emptyOrigin = try await emptyServer.start()
        let emptyURL = emptyOrigin.appendingPathComponent("Movies/AlwaysEmpty.mkv")
        let emptyProvider = WebDAVDriveProvider(
            id: "webdav:always-empty", displayName: "AlwaysEmpty",
            baseURL: emptyOrigin, credentials: { nil }, retryPolicy: fastRetry
        )
        let emptyRegistry = RemoteDriveRegistry()
        emptyRegistry.setProviders([emptyProvider], for: .webDAV)

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = emptyRegistry
            do {
                try await coordinator.open(.init(source: .url(emptyURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected body failure on always-empty drive")
            } catch {
                assertBodyFailure(error, isQuarkFS: false)
            }
        }
        #expect(emptyServer.requests.map { "\($0.method) \($0.path) \($0.headers["range"] ?? "-")" } == [
            "GET /Movies/AlwaysEmpty.mkv bytes=0-3",
            "GET /Movies/AlwaysEmpty.mkv bytes=0-3"
        ], "Always-empty resolveForOpen must send exactly 2 requests (initial + 1 retry)")

        // 8c. Cache route ON: 1st delivery response resets after 206 headers, 2nd+ are healthy ->
        // confirmation sees bytes and direct fallback recovers cleanly.
        let cacheDeliveryHits = OSAllocatedUnfairLock(initialState: 0)
        let flakyDelivery = try RawLoopbackBodyServer { _ in
            let hit = cacheDeliveryHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("ETag", "\"flaky-cdn\""),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "audio/wav"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("ETag", "\"flaky-cdn\""),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { flakyDelivery.stop() }
        let flakyDeliveryURL = (try await flakyDelivery.start()).appendingPathComponent("cdn/Flaky.wav")
        let redirectDav = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: Int64(payload.count), etag: "\"flaky-cdn\""))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", flakyDeliveryURL.absoluteString), ("Content-Length", "0")],
                         body: Data())
        }
        defer { redirectDav.stop() }
        let redirectDavOrigin = try await redirectDav.start()
        let redirectDavURL = redirectDavOrigin.appendingPathComponent("Movies/Flaky.wav")
        let redirectProvider = WebDAVDriveProvider(
            id: "webdav:flaky-cache", displayName: "FlakyCache",
            baseURL: redirectDavOrigin, credentials: { nil }, retryPolicy: fastRetry
        )
        let redirectRegistry = RemoteDriveRegistry()
        redirectRegistry.setProviders([redirectProvider], for: .webDAV)

        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)

        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = redirectRegistry
            var attemptedURLs: [URL] = []
            coordinator.scriptedEngineOpen = { _, media in
                attemptedURLs.append(media.url)
                let bytes = try await self.readURLOnce(media.url)
                #expect(bytes == payload)
            }
            try await coordinator.open(.init(source: .url(redirectDavURL), autoplay: false, enginePreference: .mpv))
            try #require(attemptedURLs.count == 2, "Must fall back from cache route to direct after confirmation sees bytes")
            #expect(RemoteCacheRouting.isCacheAddress(attemptedURLs[0]))
            #expect(attemptedURLs[1] == flakyDeliveryURL)
        }
        #expect(flakyDelivery.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET bytes=0-",
            "GET bytes=0-",
            "GET -"
        ], "Open-ended cache run reset -> 1 confirm GET -> 1 direct engine GET")

        // 8d. Always-empty delivery through cache route ON: 1 cache block GET + 1 confirm GET = 2 total, no direct fallback.
        let alwaysEmptyDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/x-matroska"),
                      ("Content-Range", "bytes 0-65535/65536"),
                      ("Content-Length", "65536"),
                      ("ETag", "\"empty-cdn\""),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { alwaysEmptyDelivery.stop() }
        let alwaysEmptyDeliveryURL = (try await alwaysEmptyDelivery.start()).appendingPathComponent("cdn/Empty.mkv")
        let emptyDav = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: 65_536, etag: "\"empty-cdn\""))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", alwaysEmptyDeliveryURL.absoluteString), ("Content-Length", "0")],
                         body: Data())
        }
        defer { emptyDav.stop() }
        let emptyDavOrigin = try await emptyDav.start()
        let emptyDavURL = emptyDavOrigin.appendingPathComponent("Movies/Empty.mkv")
        let emptyCacheRegistry = RemoteDriveRegistry()
        emptyCacheRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:empty-cache", displayName: "EmptyCache",
                                baseURL: emptyDavOrigin, credentials: { nil }, retryPolicy: fastRetry)
        ], for: .webDAV)

        let emptyCacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: emptyCacheDir) }
        let emptyCache = RemoteMediaCache(root: emptyCacheDir, enabled: true)

        try await withCoordinator(cache: emptyCache) { coordinator, _ in
            coordinator.drives = emptyCacheRegistry
            var openAttempts = 0
            coordinator.scriptedEngineOpen = { _, media in
                openAttempts += 1
                _ = try await self.readURLOnce(media.url)
            }
            do {
                try await coordinator.open(.init(source: .url(emptyDavURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected body failure on always-empty cached delivery")
            } catch {
                assertBodyFailure(error, isQuarkFS: false)
            }
            #expect(openAttempts == 1)
        }
        #expect(alwaysEmptyDelivery.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET bytes=0-",
            "GET bytes=0-"
        ], "Always-empty cache route must send exactly 1 open-ended cache run GET (no retry) + 1 confirm GET")
        #expect(await emptyCache.usage() == 0)
        #expect(await emptyCache.entryCount() == 0)
    }

    // MARK: 9. F2: Confirmation probe runs at most once per open generation, covers .timeout, and uses its own connect timeout

    @Test func afterFailureConfirmationRunsAtMostOncePerOpenAcrossAllPathsIncludingTimeout() async throws {
        let payload = Self.silentWAV

        // 9a. Non-empty corrupt file on cached-resolution retry (2 engine starts in 1 open):
        // confirmation runs ONCE and is reused for the refreshed attempt.
        let healthyDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("ETag", "\"corrupt-v1\""),
                      ("Accept-Ranges", "bytes")
                  ],
                  body: payload)
        }
        defer { healthyDelivery.stop() }
        let healthyDeliveryURL = (try await healthyDelivery.start()).appendingPathComponent("cdn/Corrupt.wav")

        let dav = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: Int64(payload.count), etag: "\"corrupt-v1\""))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", healthyDeliveryURL.absoluteString), ("Content-Length", "0")],
                         body: Data())
        }
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let stableURL = davOrigin.appendingPathComponent("Movies/Corrupt.wav")
        let registry = RemoteDriveRegistry()
        registry.setProviders([
            WebDAVDriveProvider(id: "webdav:once", displayName: "Once", baseURL: davOrigin, credentials: { nil })
        ], for: .webDAV)

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = registry
            // Pre-seed DriveResolutionCache so a single open attempts both the cached hit and the refreshed retry.
            let stableSource = MediaSource(url: stableURL, kind: .url)
            let cachedResolved = MediaSource(url: healthyDeliveryURL, kind: .url, title: "Corrupt.wav")
            coordinator.driveResolutionCache.store(cachedResolved, source: stableSource, resolver: registry,
                                                   expectedRevision: registry.resolutionCacheRevision)
            var attempts = 0
            coordinator.scriptedEngineOpen = { _, _ in
                attempts += 1
                throw FlayerError(category: .decoderFailure, message: "corrupt file")
            }
            healthyDelivery.clearRequests()
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected decoderFailure")
            } catch let error as FlayerError {
                #expect(error.category == .decoderFailure && error.message == "corrupt file")
            }
            #expect(attempts == 2, "Cached hit + refreshed resolution must both run for a non-empty corrupt file")
            #expect(healthyDelivery.requests.count == 1, "Confirmation probe must run at most once per open generation")
        }

        // 9b. Cache ON with transient empty block -> confirmation sees non-empty -> direct fallback fails -> still 1 confirmation!
        let transientHits = OSAllocatedUnfairLock(initialState: 0)
        let transientDelivery = try RawLoopbackBodyServer { _ in
            let hit = transientHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("ETag", "\"t-v1\""),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "audio/wav"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("ETag", "\"t-v1\""),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { transientDelivery.stop() }
        let transientDeliveryURL = (try await transientDelivery.start()).appendingPathComponent("cdn/TransFail.wav")
        let transientDav = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: Int64(payload.count), etag: "\"t-v1\""))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", transientDeliveryURL.absoluteString), ("Content-Length", "0")],
                         body: Data())
        }
        defer { transientDav.stop() }
        let transientDavOrigin = try await transientDav.start()
        let transientStable = transientDavOrigin.appendingPathComponent("Movies/TransFail.wav")
        let transientRegistry = RemoteDriveRegistry()
        transientRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:trans-fail", displayName: "TransFail", baseURL: transientDavOrigin, credentials: { nil })
        ], for: .webDAV)
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)

        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = transientRegistry
            var attempts = 0
            coordinator.scriptedEngineOpen = { _, media in
                attempts += 1
                if RemoteCacheRouting.isCacheAddress(media.url) {
                    _ = try await self.readURLOnce(media.url)
                }
                throw FlayerError(category: .decoderFailure, message: "corrupt direct")
            }
            do {
                try await coordinator.open(.init(source: .url(transientStable), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected decoderFailure")
            } catch let error as FlayerError {
                #expect(error.category == .decoderFailure && error.message == "corrupt direct")
            }
            #expect(attempts == 2)
            #expect(transientDelivery.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
                "GET bytes=0-",
                "GET bytes=0-"
            ], "Must not run a second confirmation probe after the direct fallback also fails")
        }

        // 9c. Engine .timeout MUST NOT skip confirmation (a no-data drive can surface as a timeout).
        let timeoutEmptyDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/x-matroska"),
                      ("Content-Range", "bytes 0-65535/65536"),
                      ("Content-Length", "65536"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { timeoutEmptyDelivery.stop() }
        let timeoutEmptyURL = (try await timeoutEmptyDelivery.start()).appendingPathComponent("cdn/TimeoutEmpty.mkv")
        let timeoutDav = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 302 Found",
                  headers: [("Location", timeoutEmptyURL.absoluteString), ("Content-Length", "0")],
                  body: Data())
        }
        defer { timeoutDav.stop() }
        let timeoutDavOrigin = try await timeoutDav.start()
        let timeoutStable = timeoutDavOrigin.appendingPathComponent("Movies/TimeoutEmpty.mkv")
        let timeoutRegistry = RemoteDriveRegistry()
        timeoutRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:timeout-empty", displayName: "TimeoutEmpty", baseURL: timeoutDavOrigin, credentials: { nil })
        ], for: .webDAV)

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = timeoutRegistry
            coordinator.scriptedEngineOpen = { _, _ in
                throw FlayerError(category: .timeout, message: FL("等待媒体打开超时"), recoveries: [.retry])
            }
            do {
                try await coordinator.open(.init(source: .url(timeoutStable), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure after .timeout")
            } catch {
                assertBodyFailure(error, isQuarkFS: false)
            }
            #expect(timeoutEmptyDelivery.requests.count == 1)
        }

        // 9d. Hung delivery server (never sends headers): confirmation uses its separate shorter connect timeout.
        let releaseHung = DispatchSemaphore(value: 0)
        let hungDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 200 OK", headers: [], body: Data(), delayResponseGate: releaseHung)
        }
        defer {
            releaseHung.signal()
            hungDelivery.stop()
        }
        let hungURL = (try await hungDelivery.start()).appendingPathComponent("cdn/Hung.mkv")
        let hungDav = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 302 Found",
                  headers: [("Location", hungURL.absoluteString), ("Content-Length", "0")],
                  body: Data())
        }
        defer { hungDav.stop() }
        let hungDavOrigin = try await hungDav.start()
        let hungStable = hungDavOrigin.appendingPathComponent("Movies/Hung.mkv")
        let hungRegistry = RemoteDriveRegistry()
        hungRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:hung", displayName: "Hung", baseURL: hungDavOrigin, credentials: { nil })
        ], for: .webDAV)

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = hungRegistry
            coordinator.driveBodyConfirmRequestTimeout = 0.25
            coordinator.driveBodyFirstByteTimeout = 8
            coordinator.scriptedEngineOpen = { _, _ in
                throw FlayerError(category: .decoderFailure, message: "engine failed")
            }
            let started = ProcessInfo.processInfo.systemUptime
            do {
                try await coordinator.open(.init(source: .url(hungStable), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected original decoderFailure")
            } catch let error as FlayerError {
                #expect(error.category == .decoderFailure && error.message == "engine failed")
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            #expect(elapsed < 3.0, "Confirmation probe must respect its shorter connect/idle timeout separately from the 8 s first-byte bound")
            #expect(hungDelivery.requests.count == 1)
        }
    }

    // MARK: 9b (S2). Refreshed delivery URL is confirmed again after an expired cached link returns 4xx

    @Test func refreshedDeliveryAddressIsConfirmedAgainAfterExpiredCachedLinkReturns4xx() async throws {
        let expiredDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 403 Forbidden",
                  headers: [("Content-Length", "0"), ("Connection", "close")],
                  body: Data())
        }
        defer { expiredDelivery.stop() }
        let expiredURL = (try await expiredDelivery.start()).appendingPathComponent("cdn/expired-token.mkv")

        let newEmptyDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/x-matroska"),
                      ("Content-Range", "bytes 0-65535/65536"),
                      ("Content-Length", "65536"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { newEmptyDelivery.stop() }
        let newEmptyURL = (try await newEmptyDelivery.start()).appendingPathComponent("cdn/fresh-empty.mkv")

        let dav = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 302 Found",
                  headers: [("Location", newEmptyURL.absoluteString), ("Content-Length", "0")],
                  body: Data())
        }
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let stableURL = davOrigin.appendingPathComponent("Movies/ExpiredThenEmpty.mkv")
        let registry = RemoteDriveRegistry()
        registry.setProviders([
            WebDAVDriveProvider(id: "webdav:s2-refresh", displayName: "S2Refresh", baseURL: davOrigin, credentials: { nil })
        ], for: .webDAV)

        try await withCoordinator(cache: nil) { coordinator, _ in
            coordinator.drives = registry
            let stableSource = MediaSource(url: stableURL, kind: .url)
            let expiredCached = MediaSource(url: expiredURL, kind: .url, title: "ExpiredThenEmpty.mkv")
            coordinator.driveResolutionCache.store(expiredCached, source: stableSource, resolver: registry,
                                                   expectedRevision: registry.resolutionCacheRevision)
            var attemptedURLs: [URL] = []
            coordinator.scriptedEngineOpen = { _, media in
                attemptedURLs.append(media.url)
                throw FlayerError(category: .decoderFailure, message: "unrecognized file format")
            }
            do {
                try await coordinator.open(.init(source: .url(stableURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure after refreshing from expired link to empty link")
            } catch {
                assertBodyFailure(error, isQuarkFS: false)
            }
            #expect(attemptedURLs == [expiredURL, newEmptyURL])
            #expect(expiredDelivery.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == ["GET bytes=0-"])
            #expect(newEmptyDelivery.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == ["GET bytes=0-"])
        }
    }

    // MARK: 10. F4: transcriptionDriveBodyFailure checks input.playbackGeneration == generation

    @Test func transcriptionDriveBodyFailureChecksPlaybackGeneration() async throws {
        let quarkURL = URL(string: "http://127.0.0.1:19871/Movies/Quark.mkv")!
        let davURL = URL(string: "http://127.0.0.1:19872/Movies/Other.mkv")!
        try await withCoordinator(cache: nil) { coordinator, _ in
            var quarkSource = MediaSource(url: quarkURL, kind: .url)
            quarkSource.driveID = "quarkfs"
            coordinator.adoptOpenedItemForTesting(quarkSource)
            let quarkInput = try coordinator.transcriptionInput()
            #expect(coordinator.transcriptionDriveBodyFailure(for: quarkInput) == DriveFileBodyFailure(isQuarkFS: true))

            // Switch to another drive item (advancing generation): stale input must return nil, never the new item's wording.
            coordinator.close()
            var davSource = MediaSource(url: davURL, kind: .url)
            davSource.driveID = "webdav:other"
            coordinator.adoptOpenedItemForTesting(davSource)
            let davInput = try coordinator.transcriptionInput()
            #expect(davInput.playbackGeneration != quarkInput.playbackGeneration)
            #expect(coordinator.transcriptionDriveBodyFailure(for: quarkInput) == nil)
            #expect(coordinator.transcriptionDriveBodyFailure(for: davInput) == DriveFileBodyFailure(isQuarkFS: false))
        }
    }

    // MARK: 11 (S3). Transcription extract confirms before failing on early body end (cache route + direct relay)

    @Test func transcriptionExtractRecoversFromTransientResetAndFailsWhenConfirmedEmpty() async throws {
        let payload = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeFFmpeg = try makeFakeExtractorScript(in: dir)

        // 11a. Cache route transient 1st-response reset -> confirm sees bytes -> falls through to direct extract -> succeeds.
        let cacheTransientHits = OSAllocatedUnfairLock(initialState: 0)
        let cacheTransientServer = try RawLoopbackBodyServer { _ in
            let hit = cacheTransientHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("ETag", "\"tr-flaky\""),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "audio/wav"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("ETag", "\"tr-flaky\""),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { cacheTransientServer.stop() }
        let cacheTransientURL = (try await cacheTransientServer.start()).appendingPathComponent("cdn/FlakyTalk.wav")
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        let flakyIdentity = RemoteCacheIdentity.drive(id: "webdav:s3-flaky", path: cacheTransientURL.absoluteString,
                                                      totalLength: Int64(payload.count), validator: .declared("etag:\"tr-flaky\""))
        let flakyDescriptor = RemoteCacheDescriptor(identity: flakyIdentity, upstream: .init(url: cacheTransientURL),
                                                    options: .init(cacheOnly: false, priority: .background, persistent: true))
        var flakySource = MediaSource(url: cacheTransientURL, kind: .url)
        flakySource.driveID = "webdav:s3-flaky"
        let wav1 = dir.appendingPathComponent("11a-cache-transient.wav")
        try await AudioExtractor(executableURL: fakeFFmpeg).extract(
            from: flakySource, to: wav1, duration: 10,
            cacheRoute: RemoteCacheRelayRoute(cache: cache, descriptor: flakyDescriptor),
            driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
        )
        #expect(try Data(contentsOf: wav1) == payload)
        #expect(cacheTransientServer.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET bytes=0-\(payload.count - 1)",
            "GET bytes=0-",
            "GET -"
        ], "Cache transient reset must confirm once and fall through to direct extract")

        // 11b. Cache route always-empty -> confirm also gets no bytes -> throws DriveFileBodyFailure with no direct extract.
        let cacheEmptyServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("ETag", "\"tr-empty\""),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { cacheEmptyServer.stop() }
        let cacheEmptyURL = (try await cacheEmptyServer.start()).appendingPathComponent("cdn/EmptyTalk.wav")
        let emptyCacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: emptyCacheDir) }
        let emptyCache = RemoteMediaCache(root: emptyCacheDir, enabled: true)
        let emptyIdentity = RemoteCacheIdentity.drive(id: "webdav:s3-empty", path: cacheEmptyURL.absoluteString,
                                                      totalLength: Int64(payload.count), validator: .declared("etag:\"tr-empty\""))
        let emptyDescriptor = RemoteCacheDescriptor(identity: emptyIdentity, upstream: .init(url: cacheEmptyURL),
                                                    options: .init(cacheOnly: false, priority: .background, persistent: true))
        var emptySource = MediaSource(url: cacheEmptyURL, kind: .url)
        emptySource.driveID = "webdav:s3-empty"
        let wav2 = dir.appendingPathComponent("11b-cache-empty.wav")
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: emptySource, to: wav2, duration: 10,
                cacheRoute: RemoteCacheRelayRoute(cache: emptyCache, descriptor: emptyDescriptor),
                driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
            )
            Issue.record("Expected DriveFileBodyFailure when cache route and confirmation are both empty")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }
        #expect(cacheEmptyServer.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET bytes=0-\(payload.count - 1)",
            "GET bytes=0-"
        ], "Confirmed-empty cache route must not run direct extract")
        #expect(await emptyCache.usage() == 0)
        #expect(await emptyCache.entryCount() == 0)

        // 11c. Direct relay (cacheRoute: nil) transient 1st-response reset -> confirm sees bytes -> retries direct extract -> succeeds.
        let relayTransientHits = OSAllocatedUnfairLock(initialState: 0)
        let relayTransientServer = try RawLoopbackBodyServer { _ in
            let hit = relayTransientHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "audio/wav"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { relayTransientServer.stop() }
        let relayTransientURL = (try await relayTransientServer.start()).appendingPathComponent("cdn/RelayFlaky.wav")
        var relayFlakySource = MediaSource(url: relayTransientURL, kind: .url)
        relayFlakySource.driveID = "webdav:s3-relay-flaky"
        let wav3 = dir.appendingPathComponent("11c-relay-transient.wav")
        try await AudioExtractor(executableURL: fakeFFmpeg).extract(
            from: relayFlakySource, to: wav3, duration: 10,
            cacheRoute: nil, driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
        )
        #expect(try Data(contentsOf: wav3) == payload)
        #expect(relayTransientServer.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET -",
            "GET bytes=0-",
            "GET -"
        ], "Direct relay transient reset must confirm once and retry direct extract")

        // 11d. Direct relay (cacheRoute: nil) always-empty -> confirm also empty -> throws DriveFileBodyFailure with no retry.
        let relayEmptyServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { relayEmptyServer.stop() }
        let relayEmptyURL = (try await relayEmptyServer.start()).appendingPathComponent("cdn/RelayEmpty.wav")
        var relayEmptySource = MediaSource(url: relayEmptyURL, kind: .url)
        relayEmptySource.driveID = "webdav:s3-relay-empty"
        let wav4 = dir.appendingPathComponent("11d-relay-empty.wav")
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: relayEmptySource, to: wav4, duration: 10,
                cacheRoute: nil, driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
            )
            Issue.record("Expected DriveFileBodyFailure when direct relay and confirmation are both empty")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }
        #expect(relayEmptyServer.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET -",
            "GET bytes=0-"
        ], "Confirmed-empty direct relay must not retry direct extract")
    }

    // MARK: 12 (T19 N2 & N3). Transcription confirmation proxy, per-hop authorize, cancellation, refresh, and AVFoundation inner catch

    @Test func transcriptionConfirmationUsesSameProxyChoiceAsPlayback() async throws {
        // Coordinator proxy choice matches playback's `configuredRemoteCacheProxy ?? WebDAVClient.proxyURL`.
        try await withCoordinator(cache: nil) { coordinator, _ in
            #expect(coordinator.transcriptionConfirmProxy() == WebDAVClient.proxyURL)
            coordinator.configuration.httpProxy = "http://127.0.0.1:18888"
            #expect(coordinator.transcriptionConfirmProxy() == URL(string: "http://127.0.0.1:18888"))
            #expect(coordinator.transcriptionConfirmProxy() == coordinator.configuredRemoteCacheProxy.resolvedURL)
        }

        // End-to-end: when confirmProxy is supplied to AudioExtractor, the confirmation request goes through it.
        let payload = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeFFmpeg = try makeFakeExtractorScript(in: dir)

        let cacheEmptyServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("ETag", "\"tr-proxy\""),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { cacheEmptyServer.stop() }
        let cacheOriginURL = (try await cacheEmptyServer.start()).appendingPathComponent("cdn/ProxyCheck.wav")

        let proxyServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { proxyServer.stop() }
        let proxyURL = try await proxyServer.start()

        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        let identity = RemoteCacheIdentity.drive(id: "webdav:n2-proxy", path: "http://drive.invalid/ProxyCheck.wav",
                                                 totalLength: Int64(payload.count), validator: .declared("etag:\"tr-proxy\""))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: cacheOriginURL),
                                               options: .init(cacheOnly: false, priority: .background, persistent: true))
        var source = MediaSource(url: URL(string: "http://drive.invalid/ProxyCheck.wav")!, kind: .url)
        source.driveID = "webdav:n2-proxy"

        let wav = dir.appendingPathComponent("n2-proxy.wav")
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: source, to: wav, duration: 10,
                cacheRoute: RemoteCacheRelayRoute(cache: cache, descriptor: descriptor),
                driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false),
                confirmProxy: proxyURL
            )
            Issue.record("Expected DriveFileBodyFailure via confirmProxy")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }
        #expect(proxyServer.requests.count == 1, "Confirmation must route through confirmProxy: \(proxyServer.requests)")
        #expect(proxyServer.requests.first?.method == "GET")
        #expect(proxyServer.requests.first?.headers["range"] == "bytes=0-")
    }

    @Test func transcriptionConfirmationSendsPerHopAuthorizeAndTreatsAuthorizeFailureAsNotEmpty() async throws {
        let payload = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeFFmpeg = try makeFakeExtractorScript(in: dir)

        // Subcase 1: authorize supplies fresh per-hop credentials for relay and confirmation; transient reset recovers.
        let hits = OSAllocatedUnfairLock(initialState: 0)
        let server = try RawLoopbackBodyServer { _ in
            let hit = hits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "audio/wav"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { server.stop() }
        let url = (try await server.start()).appendingPathComponent("dav/AuthedTalk.wav")
        let authCounter = OSAllocatedUnfairLock(initialState: 0)
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "quarkfs"
        let wav1 = dir.appendingPathComponent("n3-auth-ok.wav")
        try await AudioExtractor(executableURL: fakeFFmpeg).extract(
            from: source, to: wav1, duration: 10,
            authorize: { candidate in
                let seq = authCounter.withLock { $0 += 1; return $0 }
                var updated = candidate
                updated.headers["Authorization"] = "Bearer hop-token-\(seq)"
                return updated
            },
            cacheRoute: nil,
            driveBodyFailure: DriveFileBodyFailure(isQuarkFS: true)
        )
        #expect(try Data(contentsOf: wav1) == payload)
        let reqs = server.requests
        #expect(reqs.count == 3, "relay + confirm + retry: \(reqs)")
        let confirmReq = try #require(reqs.first { $0.headers["range"] == "bytes=0-" })
        #expect(confirmReq.headers["authorization"]?.hasPrefix("Bearer hop-token-") == true,
                "confirmation must send the fresh per-hop Authorization header")
        #expect(Set(reqs.compactMap { $0.headers["authorization"] }).count == 3,
                "each hop must compute a fresh Authorization header")

        // Subcase 2: authorize throws during confirmation -> confirmation ends silently (not proven empty) rather than throwing DriveFileBodyFailure.
        let failServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { failServer.stop() }
        let failURL = (try await failServer.start()).appendingPathComponent("dav/AuthThrows.wav")
        let authCalls = OSAllocatedUnfairLock(initialState: 0)
        var failSource = MediaSource(url: failURL, kind: .url)
        failSource.driveID = "quarkfs"
        let wav2 = dir.appendingPathComponent("n3-auth-fail.wav")
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: failSource, to: wav2, duration: 10,
                authorize: { candidate in
                    let call = authCalls.withLock { $0 += 1; return $0 }
                    if call >= 2 { throw FlayerError(category: .permissionDenied, message: "auth unavailable") }
                    var updated = candidate
                    updated.headers["Authorization"] = "Bearer initial-only"
                    return updated
                },
                cacheRoute: nil,
                driveBodyFailure: DriveFileBodyFailure(isQuarkFS: true)
            )
            Issue.record("Expected extraction failure when retry authorize throws")
        } catch {
            #expect(!DriveFileBodyFailure.isBodyFailure(error),
                    "authorize failure during confirmation must not mislabel the file as empty body: \(error)")
        }
        #expect(!FileManager.default.fileExists(atPath: wav2.path))
    }

    @Test func transcriptionConfirmationHonorsCancellationWithoutRetrying() async throws {
        let payload = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeFFmpeg = try makeFakeExtractorScript(in: dir)

        let confirmEntered = DispatchSemaphore(value: 0)
        let holdGate = DispatchSemaphore(value: 0)
        defer { holdGate.signal() }
        let hits = OSAllocatedUnfairLock(initialState: 0)
        let server = try RawLoopbackBodyServer { _ in
            let hit = hits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            confirmEntered.signal()
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [],
                         body: Data(),
                         delayResponseGate: holdGate)
        }
        defer { server.stop() }
        let url = (try await server.start()).appendingPathComponent("cdn/CancelConfirm.wav")
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "webdav:cancel-confirm"
        let wav = dir.appendingPathComponent("n3-cancel.wav")

        let task = Task {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: source, to: wav, duration: 10,
                cacheRoute: nil, driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
            )
        }
        let entered = await Task.detached(priority: .userInitiated) {
            confirmEntered.wait(timeout: .now() + .seconds(10)) == .success
        }.value
        #expect(entered, "Confirmation request never arrived")
        task.cancel()
        do {
            try await task.value
            Issue.record("Expected CancellationError when cancelled during confirmation")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(server.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET -",
            "GET bytes=0-"
        ], "Cancelled confirmation must not retry extraction")
        #expect(!FileManager.default.fileExists(atPath: wav.path))
    }

    @Test func transcriptionRefreshAfterConfirmationConfirmsNewAddress() async throws {
        let payload = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeFFmpeg = try makeFakeExtractorScript(in: dir)

        // Old URL: hit 1 empty 206 -> confirm gets 401 (not proven empty) -> retry gets 401 (.expired -> triggers refresh).
        let oldHits = OSAllocatedUnfairLock(initialState: 0)
        let oldServer = try RawLoopbackBodyServer { _ in
            let hit = oldHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "audio/wav"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 401 Unauthorized", headers: [("Connection", "close")], body: Data())
        }
        defer { oldServer.stop() }
        let oldURL = (try await oldServer.start()).appendingPathComponent("cdn/Expired.wav")

        // New refreshed URL: always empty 206 -> must be confirmed again (not skipped by old URL's confirmation) and throw DriveFileBodyFailure.
        let newServer = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "audio/wav"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { newServer.stop() }
        let newURL = (try await newServer.start()).appendingPathComponent("cdn/RefreshedEmpty.wav")

        let refreshCount = OSAllocatedUnfairLock(initialState: 0)
        var oldSource = MediaSource(url: oldURL, kind: .url)
        oldSource.driveID = "webdav:s3-refresh"
        var refreshedSource = MediaSource(url: newURL, kind: .url)
        refreshedSource.driveID = "webdav:s3-refresh"
        let refreshedSnapshot = refreshedSource

        let wav = dir.appendingPathComponent("n3-refresh.wav")
        do {
            try await AudioExtractor(executableURL: fakeFFmpeg).extract(
                from: oldSource, to: wav, duration: 10,
                refresh: {
                    refreshCount.withLock { $0 += 1 }
                    return refreshedSnapshot
                },
                cacheRoute: nil,
                driveBodyFailure: DriveFileBodyFailure(isQuarkFS: false)
            )
            Issue.record("Expected DriveFileBodyFailure after refresh confirms empty new URL")
        } catch {
            assertBodyFailure(error, isQuarkFS: false)
        }
        #expect(refreshCount.withLock { $0 } == 1)
        #expect(oldServer.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET -",
            "GET bytes=0-",
            "GET -"
        ])
        #expect(newServer.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
            "GET -",
            "GET bytes=0-"
        ], "Refreshed address must be confirmed again and stop without a second retry when empty")
    }

    @Test func automaticAVFoundationInnerCatchConfirmsCacheRouteAndHandlesEmptyAndTransientCases() async throws {
        let payload = Self.silentWAV

        // Subcase 1: confirmed empty on cache route -> throws DriveFileBodyFailure with zero mpv fallback and zero direct retry.
        let emptyDelivery = try RawLoopbackBodyServer { _ in
            .init(statusLine: "HTTP/1.1 206 Partial Content",
                  headers: [
                      ("Content-Type", "video/mp4"),
                      ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                      ("Content-Length", "\(payload.count)"),
                      ("ETag", "\"av-empty\""),
                      ("Accept-Ranges", "bytes"),
                      ("Connection", "close")
                  ],
                  body: Data(),
                  closeImmediatelyAfterBody: true)
        }
        defer { emptyDelivery.stop() }
        let emptyDeliveryURL = (try await emptyDelivery.start()).appendingPathComponent("cdn/AVEmpty.mp4")
        let emptyDav = try RawLoopbackBodyServer { req in
            if req.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml")],
                             body: Self.propfindBody(path: req.path, size: Int64(payload.count), etag: "\"av-empty\""))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", emptyDeliveryURL.absoluteString)],
                         body: Data())
        }
        defer { emptyDav.stop() }
        let emptyDavOrigin = try await emptyDav.start()
        let emptyRegistry = RemoteDriveRegistry()
        emptyRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:av-empty", displayName: "AVEmpty", baseURL: emptyDavOrigin, credentials: { nil })
        ], for: .webDAV)
        let emptyCacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: emptyCacheDir) }
        let emptyCache = RemoteMediaCache(root: emptyCacheDir, enabled: true)

        try await withCoordinator(cache: emptyCache) { coordinator, _ in
            coordinator.drives = emptyRegistry
            coordinator.forceAutomaticAVFoundationForTesting = true
            var attempts: [(FlayerEngineKind, Bool)] = []
            coordinator.scriptedEngineOpen = { engine, media in
                attempts.append((engine, RemoteCacheRouting.isCacheAddress(media.url)))
                _ = try await self.readURLOnce(media.url)
            }
            do {
                try await coordinator.open(.init(source: .url(emptyDavOrigin.appendingPathComponent("AVEmpty.mp4")), autoplay: false))
                Issue.record("Expected DriveFileBodyFailure on automatic AVFoundation empty cache route")
            } catch {
                assertBodyFailure(error, isQuarkFS: false)
            }
            #expect(attempts.count == 1 && attempts[0].0 == .avfoundation && attempts[0].1 == true,
                    "Empty cache route under automatic AVFoundation must not fall back to mpv or retry direct: \(attempts)")
        }

        // Subcase 2: transient reset on cache route -> inner catch confirms (bytes arrive -> memo .notProvenEmpty),
        // rethrows so startEngine releases cache and retries direct AVFoundation -> direct AVFoundation fails ->
        // inner catch replays memo (0 extra confirm GETs) and falls back to direct mpv, which succeeds.
        let transientHits = OSAllocatedUnfairLock(initialState: 0)
        let transientDelivery = try RawLoopbackBodyServer { _ in
            let hit = transientHits.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [
                                 ("Content-Type", "video/mp4"),
                                 ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                                 ("Content-Length", "\(payload.count)"),
                                 ("ETag", "\"av-flaky\""),
                                 ("Accept-Ranges", "bytes"),
                                 ("Connection", "close")
                             ],
                             body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "video/mp4"),
                             ("Content-Range", "bytes 0-\(payload.count - 1)/\(payload.count)"),
                             ("Content-Length", "\(payload.count)"),
                             ("ETag", "\"av-flaky\""),
                             ("Accept-Ranges", "bytes")
                         ],
                         body: payload)
        }
        defer { transientDelivery.stop() }
        let transientDeliveryURL = (try await transientDelivery.start()).appendingPathComponent("cdn/AVFlaky.mp4")
        let transientDav = try RawLoopbackBodyServer { req in
            if req.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml")],
                             body: Self.propfindBody(path: req.path, size: Int64(payload.count), etag: "\"av-flaky\""))
            }
            return .init(statusLine: "HTTP/1.1 302 Found",
                         headers: [("Location", transientDeliveryURL.absoluteString)],
                         body: Data())
        }
        defer { transientDav.stop() }
        let transientDavOrigin = try await transientDav.start()
        let transientRegistry = RemoteDriveRegistry()
        transientRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:av-flaky", displayName: "AVFlaky", baseURL: transientDavOrigin, credentials: { nil })
        ], for: .webDAV)
        let transientCacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: transientCacheDir) }
        let transientCache = RemoteMediaCache(root: transientCacheDir, enabled: true)

        try await withCoordinator(cache: transientCache) { coordinator, _ in
            coordinator.drives = transientRegistry
            coordinator.forceAutomaticAVFoundationForTesting = true
            var attempts: [(FlayerEngineKind, Bool)] = []
            coordinator.scriptedEngineOpen = { engine, media in
                let isCache = RemoteCacheRouting.isCacheAddress(media.url)
                attempts.append((engine, isCache))
                if isCache {
                    _ = try await self.readURLOnce(media.url)
                } else if engine == .avfoundation {
                    throw FlayerError(category: .decoderFailure, message: FL("AVFoundation 无法打开此媒体"),
                                      recoveries: [.switchEngine(.mpv)])
                }
                // Direct mpv fallback succeeds.
            }
            try await coordinator.open(.init(source: .url(transientDavOrigin.appendingPathComponent("AVFlaky.mp4")), autoplay: false))
            #expect(attempts.map { "\($0.0.rawValue):\($0.1 ? "cache" : "direct")" } == [
                "avfoundation:cache",
                "avfoundation:direct",
                "mpv:direct"
            ], "Transient cache reset must release cache, retry direct AVFoundation, then fall back to direct mpv")
            #expect(transientDelivery.requests.map { "\($0.method) \($0.headers["range"] ?? "-")" } == [
                "GET bytes=0-",
                "GET bytes=0-"
            ], "One open-ended cache run plus one confirmation probe; memo must prevent a second confirmation on the direct AVFoundation failure")
        }
    }

    // MARK: Combined T27 — the two samples of the pre-direct body check share one first-byte deadline

    /// Sample 1 closes empty at once, sample 2 stays silent after its headers. Both samples together get ONE first-byte
    /// deadline (scaled to 0.6 s; the back-off between them is not charged): the open reports the no-data failure and
    /// the engine is never started. Before the shared deadline sample 2 counted as "slow, not empty" and the engine started.
    @Test func secondPreDirectSampleThatStaysSilentReportsNoDataWithoutStartingTheEngine() async throws {
        let announced: Int64 = 65_536
        let bodyRequests = OSAllocatedUnfairLock(initialState: 0)
        let server = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                // No ETag: no cache route, so the open takes the direct route with the pre-direct body check.
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Data("""
                             <?xml version="1.0" encoding="utf-8"?>
                             <D:multistatus xmlns:D="DAV:"><D:response><D:href>\(request.path)</D:href><D:propstat><D:prop>
                             <D:resourcetype/><D:getcontentlength>\(announced)</D:getcontentlength></D:prop>
                             <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
                             """.utf8))
            }
            let head: [(String, String)] = [("Content-Type", "video/x-matroska"),
                                            ("Content-Range", "bytes 0-\(announced - 1)/\(announced)"),
                                            ("Content-Length", "\(announced)"), ("Accept-Ranges", "bytes"),
                                            ("Connection", "close")]
            if request.headers["range"] == "bytes=0-3" {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [("Content-Type", "video/x-matroska"), ("Content-Range", "bytes 0-3/\(announced)"),
                                       ("Content-Length", "4"), ("Connection", "close")],
                             body: Data([0x1A, 0x45, 0xDF, 0xA3]))
            }
            let hit = bodyRequests.withLock { $0 += 1; return $0 }
            if hit == 1 {
                return .init(statusLine: "HTTP/1.1 206 Partial Content", headers: head, body: Data(),
                             closeImmediatelyAfterBody: true)
            }
            // Headers now, the body only after a long time: silent for the whole check.
            return .init(statusLine: "HTTP/1.1 206 Partial Content", headers: head,
                         body: Data(repeating: 0x5A, count: Int(announced)), delayBodySeconds: 30)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let fileURL = origin.appendingPathComponent("Movies/Silent.mkv")
        let sleeps = OSAllocatedUnfairLock(initialState: [Duration]())
        let provider = WebDAVDriveProvider(
            id: "webdav:one-deadline", displayName: "OneDeadline", baseURL: origin, credentials: { nil },
            retryPolicy: WebDAVRetryPolicy(sleep: { delay in sleeps.withLock { $0.append(delay) } })
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        // A cache is on (so the probe skips its own body wait) but without a validator no route can be made.
        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = registry
            coordinator.driveBodyFirstByteTimeout = 0.6
            coordinator.driveBodyConfirmRequestTimeout = 0.6
            var engineStarts = 0
            coordinator.scriptedEngineOpen = { _, _ in engineStarts += 1 }
            let clock = ContinuousClock()
            let started = clock.now
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected the no-data failure")
            } catch let error as FlayerError {
                #expect(DriveFileBodyFailure.isBodyFailure(error))
                #expect(error.message == DriveFileBodyFailure.title)
                #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: false))
            }
            #expect(engineStarts == 0, "A silent second sample after an empty first one must not start the engine")
            #expect(bodyRequests.withLock { $0 } == 2, "Exactly two body samples")
            #expect(sleeps.withLock { $0 } == [.milliseconds(300)], "One back-off between the samples")
            #expect(clock.now - started < .seconds(10), "Generous bound only: the 30 s silent body is never waited for")
        }
    }

    /// combined:F3 - the second sample gets what the first left. The shared first-byte deadline is 2.4 s; sample 1 answers
    /// its headers at once but ends the empty body only after 1.8 s (most of the budget), sample 2 stays silent. The whole
    /// check then ends after about 1.8 s + 0.6 s (the back-off is a recorded no-op), far below the 4.2 s it would take if
    /// sample 2 got a fresh budget. Every deciding margin is at least 0.5 s (sample 1 against the budget: 0.6 s).
    @Test func secondPreDirectSampleOnlyGetsTheBudgetTheFirstLeft() async throws {
        let announced: Int64 = 65_536
        let bodyRequests = OSAllocatedUnfairLock(initialState: 0)
        let server = try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Data("""
                             <?xml version="1.0" encoding="utf-8"?>
                             <D:multistatus xmlns:D="DAV:"><D:response><D:href>\(request.path)</D:href><D:propstat><D:prop>
                             <D:resourcetype/><D:getcontentlength>\(announced)</D:getcontentlength></D:prop>
                             <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
                             """.utf8))
            }
            let head: [(String, String)] = [("Content-Type", "video/x-matroska"),
                                            ("Content-Range", "bytes 0-\(announced - 1)/\(announced)"),
                                            ("Content-Length", "\(announced)"), ("Accept-Ranges", "bytes"),
                                            ("Connection", "close")]
            if request.headers["range"] == "bytes=0-3" {
                return .init(statusLine: "HTTP/1.1 206 Partial Content",
                             headers: [("Content-Type", "video/x-matroska"), ("Content-Range", "bytes 0-3/\(announced)"),
                                       ("Content-Length", "4"), ("Connection", "close")],
                             body: Data([0x1A, 0x45, 0xDF, 0xA3]))
            }
            let hit = bodyRequests.withLock { $0 += 1; return $0 }
            if hit == 1 {
                // Delayed empty answer: the body ends with no byte after 1.8 s.
                return .init(statusLine: "HTTP/1.1 206 Partial Content", headers: head, body: Data(),
                             delayBodySeconds: 1.8)
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content", headers: head,
                         body: Data(repeating: 0x5A, count: Int(announced)), delayBodySeconds: 30)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let fileURL = origin.appendingPathComponent("Movies/Left.mkv")
        let sleeps = OSAllocatedUnfairLock(initialState: [Duration]())
        let provider = WebDAVDriveProvider(
            id: "webdav:budget-left", displayName: "BudgetLeft", baseURL: origin, credentials: { nil },
            retryPolicy: WebDAVRetryPolicy(sleep: { delay in sleeps.withLock { $0.append(delay) } })
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)

        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true)
        try await withCoordinator(cache: cache) { coordinator, _ in
            coordinator.drives = registry
            coordinator.driveBodyFirstByteTimeout = 2.4
            coordinator.driveBodyConfirmRequestTimeout = 2.4
            var engineStarts = 0
            coordinator.scriptedEngineOpen = { _, _ in engineStarts += 1 }
            let clock = ContinuousClock()
            let started = clock.now
            do {
                try await coordinator.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected the no-data failure")
            } catch let error as FlayerError {
                #expect(DriveFileBodyFailure.isBodyFailure(error))
            }
            let elapsed = clock.now - started
            #expect(engineStarts == 0)
            #expect(bodyRequests.withLock { $0 } == 2, "Exactly two body samples")
            #expect(sleeps.withLock { $0 } == [.milliseconds(300)], "One back-off between the samples")
            #expect(elapsed > .seconds(1.8), "Sample 1 really used most of the budget: \(elapsed)")
            #expect(elapsed < .seconds(3.3), "One budget (2.4 s) plus slack, not a fresh budget for sample 2 (4.2 s): \(elapsed)")
        }
    }

    // MARK: 13. Bytes the library received but did not hand over (task metrics) are not "no data"

    /// A drive answer of `bodyBytes` body bytes out of `total` promised, then the end of the stream. With
    /// `bodyBytes == 0` it is the pinned no-data answer (head, nothing, close).
    private static func shortBodyServer(bodyBytes: Int, total: Int = 65_536, etag: String) throws -> RawLoopbackBodyServer {
        try RawLoopbackBodyServer { request in
            if request.method == "PROPFIND" {
                return .init(statusLine: "HTTP/1.1 207 Multi-Status",
                             headers: [("Content-Type", "application/xml; charset=utf-8")],
                             body: Self.propfindBody(path: request.path, size: Int64(total)))
            }
            return .init(statusLine: "HTTP/1.1 206 Partial Content",
                         headers: [
                             ("Content-Type", "video/x-matroska"),
                             ("Content-Range", "bytes 0-\(total - 1)/\(total)"),
                             ("Content-Length", "\(total)"),
                             ("ETag", "\"\(etag)\""),
                             ("Connection", "close")
                         ],
                         body: Data(repeating: 0x42, count: bodyBytes),
                         closeImmediatelyAfterBody: true,
                         splitCloseAfterBody: bodyBytes > 0)
        }
    }

    private static func getCount(_ server: RawLoopbackBodyServer) -> Int {
        server.requests.filter { $0.method == "GET" }.count
    }

    /// (a) Cache transport. The test seam makes the delegate ignore `didReceive data` while the task metrics still
    /// count the 8 KB, which is what URLSession sometimes does by itself. The answer is a lost connection (retried
    /// by the fetcher's ordinary rules), never the no-data class. Mutation proof: in `Body.complete` use
    /// `receivedBytes` instead of `max(receivedBytes, Int(clamping: wireBytes))` and this test fails.
    @Test func transportReceivedButUndeliveredBytesAreALostConnectionNotNoData() async throws {
        let total = 65_536
        let server = try Self.shortBodyServer(bodyBytes: 8_192, total: total, etag: "lost-tr")
        defer { server.stop() }
        let url = (try await server.start()).appendingPathComponent("Movies/LostTransport.mkv")

        let transport = RemoteCacheHTTPTransport.live(dropDataCallbacksForTesting: true)
        let exchange = try await transport.open(.init(url: url), method: "GET", range: "bytes=0-\(total - 1)")
        var caught: RemoteCacheFetchError?
        do { while try await exchange.next() != nil {} } catch let error as RemoteCacheFetchError { caught = error }
        #expect(caught == .upstream, "wire bytes at or over the prefix: ordinary lost connection, got \(String(describing: caught))")

        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true,
                                     transport: .live(dropDataCallbacksForTesting: true),
                                     retryDelays: [.milliseconds(20), .milliseconds(20)])
        let identity = RemoteCacheIdentity.drive(id: "webdav:lost-tr", path: url.absoluteString,
                                                 totalLength: Int64(total), validator: .declared("etag:\"lost-tr\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(identity: identity, upstream: .init(url: url))))
        server.clearRequests()
        _ = try? await readURLOnce(local)
        #expect(await cache.bodyEndedEarly(for: local) == false)
        #expect(Self.getCount(server) == 3, "initial request plus the two ordinary retries, got \(Self.getCount(server))")
        await cache.release(local)
        #expect(await cache.usage() == 0)
    }

    /// (b) The opposite for the transport: the server sent no body byte, so the metrics count 0 and the answer is
    /// still the no-data class (one request, not retried), with the seam on or off.
    @Test(arguments: [false, true])
    func transportZeroWireBytesStillNoData(dropData: Bool) async throws {
        let total = 65_536
        let server = try Self.shortBodyServer(bodyBytes: 0, total: total, etag: "none-tr")
        defer { server.stop() }
        let url = (try await server.start()).appendingPathComponent("Movies/NoneTransport.mkv")

        let transport = RemoteCacheHTTPTransport.live(dropDataCallbacksForTesting: dropData)
        let exchange = try await transport.open(.init(url: url), method: "GET", range: "bytes=0-\(total - 1)")
        var caught: RemoteCacheFetchError?
        do { while try await exchange.next() != nil {} } catch let error as RemoteCacheFetchError { caught = error }
        #expect(caught == .endedEarly)

        let cacheDir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(root: cacheDir, enabled: true,
                                     transport: .live(dropDataCallbacksForTesting: dropData),
                                     retryDelays: [.milliseconds(20), .milliseconds(20)])
        let identity = RemoteCacheIdentity.drive(id: "webdav:none-tr", path: url.absoluteString,
                                                 totalLength: Int64(total), validator: .declared("etag:\"none-tr\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(identity: identity, upstream: .init(url: url))))
        server.clearRequests()
        _ = try? await readURLOnce(local)
        #expect(await cache.bodyEndedEarly(for: local) == true)
        #expect(Self.getCount(server) == 1, "no data is not retried, got \(Self.getCount(server))")
        await cache.release(local)
    }

    /// (a) WebDAV probe: the open probe (`resolve`), the post-failure confirmation (`confirmBody`) and the coordinator's
    /// direct open all see "head, 8 KB the library counted but never delivered, close". None may report the
    /// no-data body failure; the engine's own error survives. Mutation proof: in `WebDAVProbe.urlSession(_:task:
    /// didCompleteWithError:)` use `state.received` instead of `max(state.received, state.wire)` and this test fails.
    @Test func probeReceivedButUndeliveredBytesAreNotProvenEmpty() async throws {
        let total = 65_536
        let server = try Self.shortBodyServer(bodyBytes: 8_192, total: total, etag: "lost-probe")
        defer { server.stop() }
        let origin = try await server.start()
        let url = origin.appendingPathComponent("Movies/LostProbe.mkv")

        try await WebDAVProbe.$dropDataCallbacksForTesting.withValue(true) {
            // Post-failure confirmation: returns, does not throw the body failure.
            try await DriveFileBodyFailure.confirmBody(for: MediaSource(url: url, kind: .url), isQuarkFS: false, proxy: nil)

            // Open probe: the 206 head is the answer.
            let provider = WebDAVDriveProvider(id: "webdav:lostprobe", displayName: "LostProbe", baseURL: origin, credentials: { nil })
            let resolved = try await provider.resolve(MediaSource(url: url, kind: .url))
            #expect(resolved.url == url)

            // Coordinator direct open: the engine's own failure is kept.
            let registry = RemoteDriveRegistry()
            registry.setProviders([provider], for: .webDAV)
            try await withCoordinator(cache: nil) { coordinator, _ in
                coordinator.drives = registry
                coordinator.scriptedEngineOpen = { _, _ in
                    throw FlayerError(category: .decoderFailure, message: "corrupt mid-stream")
                }
                do {
                    try await coordinator.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
                    Issue.record("Expected original failure")
                } catch let error as FlayerError {
                    #expect(!DriveFileBodyFailure.isBodyFailure(error), "got \(error)")
                    #expect(error.category == .decoderFailure && error.message == "corrupt mid-stream")
                }
            }
        }
    }

    /// (b) Zero wire bytes is still "no data" for the probe, with the same request counts as without the seam.
    @Test func probeZeroWireBytesStillNoDataWithTheSameRequestCounts() async throws {
        let server = try Self.shortBodyServer(bodyBytes: 0, etag: "none-probe")
        defer { server.stop() }
        let origin = try await server.start()
        let url = origin.appendingPathComponent("Movies/NoneProbe.mkv")
        let provider = WebDAVDriveProvider(id: "webdav:noneprobe", displayName: "NoneProbe", baseURL: origin, credentials: { nil })

        var counts: [Int] = []
        for dropData in [false, true] {
            server.clearRequests()
            try await WebDAVProbe.$dropDataCallbacksForTesting.withValue(dropData) {
                do {
                    try await DriveFileBodyFailure.confirmBody(for: MediaSource(url: url, kind: .url), isQuarkFS: false, proxy: nil)
                    Issue.record("Expected the body failure from confirmBody (dropData \(dropData))")
                } catch { assertBodyFailure(error, isQuarkFS: false) }
                do {
                    _ = try await provider.resolve(MediaSource(url: url, kind: .url))
                    Issue.record("Expected the body failure from resolve (dropData \(dropData))")
                } catch { assertBodyFailure(error, isQuarkFS: false) }
            }
            counts.append(Self.getCount(server))
        }
        #expect(counts.count == 2 && counts[0] == counts[1], "request counts without and with the seam: \(counts)")
        #expect(counts.first == 2, "one confirmation GET and one open GET, got \(counts)")
    }

    /// (a) LoopbackAudioRelay: head, 8 KB the library counted but never delivered, close. `bodyEndedEarly` stays false.
    /// Mutation proof: in `Transfer.complete` use `receivedBytes` instead of `max(receivedBytes, wireBytes)` and this fails.
    @Test func relayReceivedButUndeliveredBytesDoNotFlagBodyEndedEarly() async throws {
        let server = try Self.shortBodyServer(bodyBytes: 8_192, etag: "lost-relay")
        defer { server.stop() }
        let url = (try await server.start()).appendingPathComponent("Movies/LostRelay.mkv")
        let relay = try LoopbackAudioRelay.$dropDataCallbacksForTesting.withValue(true) {
            try LoopbackAudioRelay(upstream: url, headers: [:])
        }
        defer { relay.close() }
        let endpoint = try await relay.start()
        _ = try? await readURLOnce(endpoint)
        #expect(relay.bodyEndedEarly == false)
    }

    /// (b) Zero wire bytes: still flagged, with the seam on.
    @Test func relayZeroWireBytesStillFlagsBodyEndedEarly() async throws {
        let server = try Self.shortBodyServer(bodyBytes: 0, etag: "none-relay")
        defer { server.stop() }
        let url = (try await server.start()).appendingPathComponent("Movies/NoneRelay.mkv")
        let relay = try LoopbackAudioRelay.$dropDataCallbacksForTesting.withValue(true) {
            try LoopbackAudioRelay(upstream: url, headers: [:])
        }
        defer { relay.close() }
        let endpoint = try await relay.start()
        _ = try? await readURLOnce(endpoint)
        #expect(relay.bodyEndedEarly == true)
        #expect(Self.getCount(server) == 1)
    }

}

// MARK: - Raw loopback server (non-ephemeral listener via RemoteCacheWiringTests)

private final class RawLoopbackBodyServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
    }

    struct Reply: @unchecked Sendable {
        let statusLine: String
        let headers: [(String, String)]
        let body: Data
        var closeImmediatelyAfterBody: Bool = false
        /// Head, then the body in two writes, then the end of the stream after `ShortBodyStreamEnd.settle`, so a
        /// reader that must SEE the short body has it before the stream ends.
        var splitCloseAfterBody: Bool = false
        var initialBodyPrefixCount: Int? = nil
        var delayBodySeconds: TimeInterval = 0
        var delayBodyGate: DispatchSemaphore? = nil
        var delayResponseGate: DispatchSemaphore? = nil
    }

    private let queue = DispatchQueue(label: "FlayerTests.RawLoopbackBodyServer")
    private let handler: @Sendable (Request) -> Reply
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recorded: [Request] = []
    private var stopped = false

    init(handler: @escaping @Sendable (Request) -> Reply) throws {
        self.handler = handler
    }

    var requests: [Request] { lock.withLock { recorded } }

    func clearRequests() { lock.withLock { recorded.removeAll() } }

    func start() async throws -> URL {
        let (listener, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            self?.accept(connection)
        }
        lock.withLock { self.listener = listener }
        return try #require(URL(string: "http://127.0.0.1:\(port)"))
    }

    func stop() {
        let (listener, active) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let l = self.listener
            self.listener = nil
            let c = Array(self.connections.values)
            self.connections.removeAll()
            return (l, c)
        }
        listener?.cancel()
        for connection in active { connection.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let allowed = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            connections[id] = connection
            return true
        }
        guard allowed else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.lock.withLock { _ = self?.connections.removeValue(forKey: id) }
            } else if case .failed = state {
                self?.lock.withLock { _ = self?.connections.removeValue(forKey: id) }
            }
        }
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            guard error == nil else { connection.cancel(); return }
            var combined = buffer
            if let data { combined.append(data) }
            guard let separator = combined.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || combined.count >= 64 * 1024 { connection.cancel(); return }
                self.readRequest(connection, buffer: combined)
                return
            }
            let headText = String(decoding: combined[..<separator.lowerBound], as: UTF8.self)
            let lines = headText.components(separatedBy: "\r\n")
            let parts = (lines.first ?? "").split(separator: " ")
            guard parts.count >= 2 else { connection.cancel(); return }
            let method = String(parts[0])
            let target = String(parts[1])
            let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                }
            }
            let req = Request(method: method, path: path, headers: headers)
            self.lock.withLock { self.recorded.append(req) }
            let reply = self.handler(req)
            self.send(reply: reply, on: connection)
        }
    }

    private func send(reply: Reply, on connection: NWConnection) {
        if let responseGate = reply.delayResponseGate {
            DispatchQueue.global(qos: .utility).async {
                _ = responseGate.wait(timeout: .now() + 10)
                connection.cancel()
            }
            return
        }
        var headerBlock = reply.statusLine + "\r\n"
        let hasContentLength = reply.headers.contains { $0.0.lowercased() == "content-length" }
        for (name, value) in reply.headers {
            headerBlock += "\(name): \(value)\r\n"
        }
        if !hasContentLength && !reply.closeImmediatelyAfterBody {
            headerBlock += "Content-Length: \(reply.body.count)\r\n"
        }
        headerBlock += "\r\n"
        let headerData = Data(headerBlock.utf8)
        if let prefixCount = reply.initialBodyPrefixCount, let gate = reply.delayBodyGate {
            var initial = headerData
            initial.append(reply.body.prefix(prefixCount))
            let remainder = Data(reply.body.dropFirst(prefixCount))
            connection.send(content: initial, completion: .contentProcessed { _ in
                DispatchQueue.global(qos: .utility).async {
                    _ = gate.wait(timeout: .now() + 5)
                    connection.send(content: remainder, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                }
            })
            return
        }
        if reply.delayBodySeconds > 0 {
            let delay = reply.delayBodySeconds
            connection.send(content: headerData, completion: .contentProcessed { _ in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                    connection.send(content: reply.body, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                }
            })
            return
        }
        if reply.splitCloseAfterBody {
            let half = max(1, reply.body.count / 2)
            let first = Data(reply.body.prefix(half))
            let second = Data(reply.body.dropFirst(half))
            connection.send(content: headerData, completion: .contentProcessed { _ in
                connection.send(content: first, completion: .contentProcessed { _ in
                    connection.send(content: second, completion: .contentProcessed { _ in
                        ShortBodyStreamEnd.end(connection, on: self.queue)
                    })
                })
            })
            return
        }
        var packet = headerData
        packet.append(reply.body)
        connection.send(content: packet, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in })
    }
}

// MARK: - Isolated QuarkFS bridge fixture (never touches ~/Library or port 8686)

private final class BodyFailureQuarkWorld: @unchecked Sendable {
    let directory: URL
    let password = String(repeating: "qF9_-", count: 8)
    private let lock = NSLock()
    private let version: String
    private let settingsData: Data
    private var listeners: [QuarkFSBridge.LoopbackListener]

    var bundle: URL { directory.appendingPathComponent("QuarkFS.app", isDirectory: true) }
    var enginePath: String { bundle.appendingPathComponent("Contents/Resources/Engine/rclone").path }
    var credentialsURL: URL { directory.appendingPathComponent("WebDAV-Credentials.json") }
    var recordURL: URL { directory.appendingPathComponent("Runtime/WebDAV-engine.json") }

    init(port: Int, version: String, withCredentials: Bool) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flayer-t19-quark-" + UUID().uuidString, isDirectory: true)
        self.version = version
        self.settingsData = try JSONSerialization.data(withJSONObject: ["infusePort": port])
        self.listeners = [.init(pid: 4242, path: directory.appendingPathComponent("QuarkFS.app/Contents/Resources/Engine/rclone").path)]
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        if withCredentials {
            try JSONSerialization.data(withJSONObject: ["username": "quarkuser", "password": password]).write(to: credentialsURL)
            chmod(credentialsURL.path, 0o600)
            try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["pid": 4242, "startSeconds": 100, "startMicroseconds": 200]).write(to: recordURL)
            chmod(recordURL.path, 0o600)
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func setListeners(_ next: [QuarkFSBridge.LoopbackListener]) {
        lock.withLock { listeners = next }
    }

    func provider() -> WebDAVDriveProvider {
        let bridge = QuarkFSBridge(
            credentialsURL: credentialsURL,
            settingsDomain: "flayer.tests.t19.quarkfs.unused",
            installedApplication: { [self] in bundle },
            installedVersion: { [self] in version },
            applicationRunning: { true },
            processFacts: { [self] pid in
                guard pid == 4242 else { return nil }
                return .init(startSeconds: 100, startMicroseconds: 200, path: enginePath, isZombie: false)
            },
            loopbackListeners: { [self] _ in lock.withLock { listeners } },
            readSettings: { [self] in settingsData }
        )
        let starter = QuarkFSStarter(bridge: bridge, launch: {}, timeout: 0.2, interval: 0.01)
        return bridge.provider(starter: starter)
    }
}
