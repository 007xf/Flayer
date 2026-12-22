import AVFoundation
import CoreGraphics
import Foundation
import Network
import Observation
import Testing
@testable import Flayer

/// Remote playback through the persistent byte cache, end to end at the coordinator: a scripted loopback
/// origin started by each test (request recording), a scripted engine that reads the URL it is given like a
/// player would, temporary cache folders and injected clocks. No real service is contacted.
@MainActor
@Suite("Remote playback through the byte cache", .serialized, .timeLimit(.minutes(1)))
struct RemoteCacheWiringTests {
    nonisolated static let blockSize = 1024
    nonisolated static let length = 5 * 1024 + 7
    nonisolated static let seed: UInt64 = 0x2f6a_91c3_0d5e_7b48

    nonisolated static func payload(_ seed: UInt64 = seed, count: Int = length) -> Data {
        var state = seed
        return Data((0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 32)
        })
    }

    // MARK: Reopen without network

    @Test func aDriveFileReadOnceIsReadAgainOnANewCacheWithoutUpstreamRequests() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            let drive = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                   version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            h.c.drives = drive
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            let first = try #require(h.engine.opened.last)
            #expect(RemoteCacheRouting.isCacheAddress(first.url))
            #expect(first.headers.isEmpty)
            #expect(h.engine.bodies.last == bytes, "seed: \(Self.seed)")
            #expect(h.origin.requests.contains { $0.method == "GET" })
            #expect(h.origin.requests.allSatisfy { $0.header("authorization") == "Basic fixture" })
            #expect(h.c.remoteCacheStatus.generation == h.c.generation)
            await h.closeAndRelease()

            let before = h.origin.requests.count
            h.c.remoteCache = h.makeCache()
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            #expect(h.engine.bodies.last == bytes, "seed: \(Self.seed)")
            #expect(h.origin.requests.count == before, "A reopen of a fully cached drive file contacts the origin")
            await h.closeAndRelease()
        }
    }

    @Test func aLinkVideoReadOnceIsReadAgainOnANewCacheWithoutBodyRequests() async throws {
        try await withHarness { h in
            let bytes = Self.payload(Self.seed ^ 7)
            h.origin.put("/cdn/rendition.mp4", bytes)
            let adapter = CachePageAdapter(page: Self.page, renditions: [h.base.appendingPathComponent("cdn/rendition.mp4")])
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: LiveSessionStore()),
                                                  capabilities: .init())
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            #expect(h.engine.bodies.last == bytes, "seed: \(Self.seed ^ 7)")
            await h.closeAndRelease()

            let bodyRequests = h.origin.requests.filter { $0.method == "GET" }.count
            #expect(bodyRequests > 0)
            h.c.remoteCache = h.makeCache()
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            #expect(h.engine.bodies.last == bytes, "seed: \(Self.seed ^ 7)")
            // The open learns the length with one HEAD request; no byte of the file is fetched again.
            #expect(h.origin.requests.filter { $0.method == "GET" }.count == bodyRequests)
            await h.closeAndRelease()
        }
    }

    // MARK: Version changes

    @Test func aChangedDriveVersionOrDirectValidatorDownloadsAgain() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            let drive = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                   version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            h.c.drives = drive
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            await h.closeAndRelease()
            var before = h.origin.gets
            // Another drive version of the file (same length): fetched again.
            drive.setVersion(.init(size: Int64(bytes.count), etag: "\"drive-v2\""))
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.engine.bodies.last == bytes)
            #expect(h.origin.gets > before, "A changed drive version must not be served from the old entry")
            await h.closeAndRelease()
            // Another length of the file: fetched again.
            let longer = Self.payload(Self.seed ^ 3, count: Self.length + 900)
            h.origin.put("/drive/film.mkv", longer)
            drive.setVersion(.init(size: Int64(longer.count), etag: "\"drive-v2\""))
            before = h.origin.gets
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.engine.bodies.last == longer)
            #expect(h.origin.gets > before)
            await h.closeAndRelease()

            // A direct link whose server ETag changes.
            let direct = h.base.appendingPathComponent("files/clip.mkv")
            h.origin.put("/files/clip.mkv", bytes, etag: "\"direct-v1\"")
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            await h.closeAndRelease()
            before = h.origin.gets
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            #expect(h.origin.gets == before, "Unchanged direct link: served from disk")
            await h.closeAndRelease()
            let changed = Self.payload(Self.seed ^ 5)
            h.origin.put("/files/clip.mkv", changed, etag: "\"direct-v2\"")
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            #expect(h.engine.bodies.last == changed, "seed: \(Self.seed ^ 5)")
            #expect(h.origin.gets > before)
            await h.closeAndRelease()
        }
    }

    // MARK: History off

    @Test func withHistoryOffNothingIsLeftOnDisk() async throws {
        try await withHarness(persistHistory: false) { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.engine.bodies.last == bytes)
            #expect(h.c.remoteCacheRoute?.persistent == false)
            await h.closeAndRelease()
            #expect(try h.cacheFiles().isEmpty)
            #expect(await h.c.remoteCache?.usage() == 0)
        }
    }

    @Test func switchingHistoryOffDuringPlaybackStopsWritingAndClearingHistoryEmptiesTheCache() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            h.engine.reads = false
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            let local = try #require(h.engine.opened.last).url
            await h.c.remoteCacheHistoryDidChange(false)?.value
            #expect(try await Self.read(local, range: nil).body == bytes)
            #expect(await h.c.remoteCache?.usage() == 0)
            #expect(try h.cacheFiles().isEmpty, "History off: the item playing now writes nothing either")
            await h.c.remoteCacheHistoryDidChange(true)?.value
            #expect(try await Self.read(local, range: nil).body == bytes)
            #expect(await h.c.remoteCache?.usage() == Int64(bytes.count))
            #expect(try !h.cacheFiles().isEmpty)
            await h.c.clearRemoteCache()?.value
            #expect(await h.c.remoteCache?.usage() == 0)
            #expect(try h.cacheFiles().isEmpty)
            await h.closeAndRelease()
        }
    }

    @Test func switchingHistoryOffKeepsTheExistingCacheIndexBytesAndInode() async throws {
        try await withHarness { h in
            let bytes = Self.payload(0x1234, count: 4 * 1024 + 3)
            let direct = h.base.appendingPathComponent("files/probe.mkv")
            h.origin.put("/files/probe.mkv", bytes, etag: "\"probe-v1\"")
            let clock = CacheIndexTestClock()
            h.c.remoteCache = h.makeCache(now: { clock.next() })
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            let identity = try #require(h.c.remoteCacheRoute?.identity)
            #expect(h.engine.bodies.last == bytes)
            await h.closeAndRelease()
            let before = try CacheIndexSnapshot(root: h.root, identity: identity)

            h.engine.reads = false
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            let route = try #require(h.c.remoteCacheRoute)
            #expect(route.persistent)
            h.c.configuration.persistHistory = false
            await h.c.remoteCacheHistoryDidChange(false)?.value
            let requests = h.origin.requests.count
            #expect(try await Self.read(route.source.url, range: nil).body == bytes)
            await h.closeAndRelease()
            #expect(h.origin.requests.count == requests)
            let after = try CacheIndexSnapshot(root: h.root, identity: identity)
            #expect(after.bytes == before.bytes)
            #expect(after.inode == before.inode)
        }
    }

    // MARK: Faults and bypass

    @Test(arguments: [false, true])
    func configuredMPVProxyRoutesPlainHTTPThroughTheCacheAndHonoursProxyPolicy(drive: Bool) async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/files/proxied.mkv", bytes, etag: "\"proxy-v1\"")
            let proxyServer = try LoopbackHTTPProxy(origin: h.origin)
            defer { proxyServer.stop() }
            let proxy = try await proxyServer.start().absoluteString
            h.c.configuration.httpProxy = proxy
            let publicDirect = try #require(URL(string: "http://media.example.invalid/files/proxied.mkv"))
            let direct = drive ? h.base.appendingPathComponent("files/proxied.mkv") : publicDirect
            let stable = drive ? Self.driveFile : publicDirect
            if drive {
                h.c.drives = CacheDrive(stable: stable, target: direct,
                                        version: .init(size: Int64(bytes.count), etag: "\"proxy-v1\""))
            }

            try await h.c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
            let input = try #require(h.engine.opened.last)
            let route = try #require(h.c.remoteCacheRoute)
            #expect(RemoteCacheRouting.isCacheAddress(input.url))
            #expect(h.c.mpvProxy(for: input, stable: MediaSource(url: stable, kind: .url)) == "")
            #expect(h.c.mpvProxy(for: route.direct, stable: MediaSource(url: stable, kind: .url)) == (drive ? "" : proxy))
            #expect(h.engine.bodies.last == bytes)
            if drive {
                #expect(proxyServer.requests.isEmpty, "Credentialed plain-HTTP drive requests must never go through the proxy")
                #expect(h.origin.gets > 0)
            } else {
                #expect(proxyServer.requests.contains { $0.method == "HEAD" && $0.target == publicDirect.absoluteString })
                #expect(proxyServer.gets > 0, "Plain-HTTP non-drive requests must fetch through the configured proxy")
            }
            await h.closeAndRelease()
        }
    }

    @Test func plainHTTPSourcesWithAProxyConfiguredReopenWithoutBodyRequests() async throws {
        try await withHarness { h in
            let driveBytes = Self.payload()
            let videoBytes = Self.payload(Self.seed ^ 0x41)
            let audioBytes = Self.payload(Self.seed ^ 0x42, count: 2 * 1024 + 9)
            h.origin.put("/drive/film.mkv", driveBytes)
            h.origin.put("/cdn/video.mp4", videoBytes, contentType: "video/mp4")
            h.origin.put("/cdn/audio.m4a", audioBytes, contentType: "audio/mp4")
            let proxyServer = try LoopbackHTTPProxy(origin: h.origin)
            defer { proxyServer.stop() }
            let proxyAddress = try await proxyServer.start().absoluteString
            h.c.configuration.httpProxy = proxyAddress

            // 1. Plain-HTTP drive carrying Authorization: never hits the proxy, caches on open 1, zero GETs on open 2.
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(driveBytes.count), etag: "\"drive-v1\""))
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false, enginePreference: .mpv))
            let firstDrive = try #require(h.engine.opened.last)
            #expect(RemoteCacheRouting.isCacheAddress(firstDrive.url))
            #expect(h.engine.bodies.last == driveBytes)
            #expect(proxyServer.requests.isEmpty)
            await h.closeAndRelease()

            let driveGetsAfterFirst = h.origin.gets
            #expect(driveGetsAfterFirst > 0)
            h.c.remoteCache = h.makeCache()
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false, enginePreference: .mpv))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            #expect(h.engine.bodies.last == driveBytes)
            #expect(h.origin.gets == driveGetsAfterFirst, "Second open of a plain-HTTP drive with proxy set must make zero GETs")
            #expect(proxyServer.requests.isEmpty)
            await h.closeAndRelease()

            // Also prove on a non-loopback plain-HTTP host (one shared live transport pool) that Authorization is never sent to the proxy.
            let liveTransport = RemoteCacheHTTPTransport.live()
            let proxyURL = try #require(URL(string: proxyAddress))
            let nonLoopbackDrive = try Self.localRefusingNonExceptionHTTPURL(path: "/drive/film.mkv")
            _ = try? await liveTransport.open(
                RemoteCacheUpstream(url: nonLoopbackDrive, headers: ["Authorization": "Basic fixture"],
                                    proxy: .override(proxyURL)),
                method: "GET", range: "bytes=0-15")
            #expect(proxyServer.requests.isEmpty, "Plain-HTTP Authorization to a non-loopback host must never touch the proxy")

            // 2. Plain-HTTP web link (plus separate plain-HTTP audio): fetches via proxy on open 1, zero GETs on open 2.
            let videoURL = try #require(URL(string: "http://cdn.example.invalid/cdn/video.mp4"))
            let audioURL = try #require(URL(string: "http://cdn.example.invalid/cdn/audio.m4a"))
            let adapter = CachePageAdapter(page: Self.page, renditions: [videoURL], audioURL: audioURL,
                                           headers: ["Referer": Self.page.absoluteString])
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: LiveSessionStore()),
                                                  capabilities: .init())
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            let firstWeb = try #require(h.engine.opened.last)
            #expect(RemoteCacheRouting.isCacheAddress(firstWeb.url))
            #expect(firstWeb.audioURL.map(RemoteCacheRouting.isCacheAddress) == true)
            #expect(h.engine.bodies.last == videoBytes)
            #expect(h.engine.audioBodies.last == audioBytes)
            #expect(proxyServer.gets > 0, "First open of a plain-HTTP web link must fetch body blocks through the proxy")
            await h.closeAndRelease()

            let proxyGetsAfterFirst = proxyServer.gets
            h.c.remoteCache = h.makeCache()
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            #expect(h.engine.bodies.last == videoBytes)
            #expect(h.engine.audioBodies.last == audioBytes)
            #expect(proxyServer.gets == proxyGetsAfterFirst,
                    "Second open of a plain-HTTP web link with proxy set must make zero upstream body requests")
            await h.closeAndRelease()

            // Warm the SAME live session pool with a proxied plain-HTTP request, then re-verify plain-HTTP Authorization stays unproxied.
            let warmExchange = try await liveTransport.open(
                RemoteCacheUpstream(url: videoURL, proxy: .override(proxyURL)),
                method: "GET", range: "bytes=0-15")
            warmExchange.cancel()
            #expect(proxyServer.requests.contains { $0.target == videoURL.absoluteString })
            let proxyCountBeforeAuth = proxyServer.requests.count
            _ = try? await liveTransport.open(
                RemoteCacheUpstream(url: nonLoopbackDrive, headers: ["Authorization": "Basic fixture"],
                                    proxy: .override(proxyURL)),
                method: "GET", range: "bytes=0-15")
            #expect(proxyServer.requests.count == proxyCountBeforeAuth,
                    "Warming the proxied plain-HTTP session must never route plain-HTTP Authorization through the proxy")
            #expect(!proxyServer.requests.contains { $0.header("authorization") != nil })
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func warmedSessionPoolKeepsPlainHTTPAuthorizationOffTheProxy() async throws {
        let origin = try CacheOrigin()
        defer { origin.stop() }
        _ = try await origin.start()
        origin.put("/files/warm.mkv", Self.payload(0x99, count: 64))
        let proxy = try LoopbackHTTPProxy(origin: origin)
        defer { proxy.stop() }
        let proxyURL = try await proxy.start()
        let transport = RemoteCacheHTTPTransport.live()

        let warm = try #require(URL(string: "http://cdn.example.invalid/files/warm.mkv"))
        let exchange = try await transport.open(RemoteCacheUpstream(url: warm, proxy: .override(proxyURL)),
                                                method: "GET", range: "bytes=0-15")
        exchange.cancel()
        #expect(proxy.requests.contains { $0.target == warm.absoluteString },
                "Precondition: warm-up plain-HTTP request must populate the pool's proxied session")

        let before = proxy.requests.count
        let credentialed = try Self.localRefusingNonExceptionHTTPURL(path: "/drive/film.mkv")
        _ = try? await transport.open(
            RemoteCacheUpstream(url: credentialed, headers: ["Authorization": "Basic fixture"],
                                proxy: .override(proxyURL)),
            method: "GET", range: "bytes=0-15")
        let userinfoCredentialed = try #require(URL(
            string: credentialed.absoluteString.replacingOccurrences(of: "http://", with: "http://user:secret@")))
        _ = try? await transport.open(
            RemoteCacheUpstream(url: userinfoCredentialed, proxy: .override(proxyURL)),
            method: "GET", range: "bytes=0-15")
        let leaked = proxy.requests.dropFirst(before)
        #expect(leaked.isEmpty, "Plain-HTTP Authorization on a warmed session pool must never reach the proxy")
        #expect(!leaked.contains { $0.header("authorization") != nil })
    }

    @Test(.timeLimit(.minutes(1)))
    func onePoolTwoProxiesEachRequestUsesItsOwnProxy() async throws {
        let origin = try CacheOrigin()
        defer { origin.stop() }
        _ = try await origin.start()
        origin.put("/files/k.mkv", Self.payload(0x9a, count: 64))
        let proxyA = try LoopbackHTTPProxy(origin: origin)
        defer { proxyA.stop() }
        let proxyB = try LoopbackHTTPProxy(origin: origin)
        defer { proxyB.stop() }
        let urlA = try await proxyA.start()
        let urlB = try await proxyB.start()
        let transport = RemoteCacheHTTPTransport.live()
        let target = try #require(URL(string: "http://cdn.example.invalid/files/k.mkv"))
        let first = try await transport.open(RemoteCacheUpstream(url: target, proxy: .override(urlA)),
                                             method: "GET", range: "bytes=0-15")
        first.cancel()
        #expect(proxyA.requests.count == 1)
        let second = try await transport.open(RemoteCacheUpstream(url: target, proxy: .override(urlB)),
                                              method: "GET", range: "bytes=0-15")
        second.cancel()
        #expect(proxyB.requests.count == 1, "Request naming proxy B must reach proxy B")
        #expect(proxyA.requests.count == 1, "Request naming proxy B must not reuse proxy A's session")
    }

    enum ProxyMatrixSourceKind: CaseIterable, Sendable {
        case driveWithAuthorization
        case driveWithoutAuthorization
        case webLink
        case webLinkWithSeparateAudio
    }

    @Test func proxyDecisionTableRoutesEligibleSourcesThroughTheCacheAndSelectsTheProxyPerRequest() async throws {
        let videoBytes = Self.payload(Self.seed ^ 0x61, count: 2 * 1024 + 5)
        let audioBytes = Self.payload(Self.seed ^ 0x62, count: 1024 + 11)
        let proxyText = "http://127.0.0.1:8899"
        let proxyURL = try #require(URL(string: proxyText))

        for proxySet in [false, true] {
            for scheme in ["http", "https"] {
                for kind in ProxyMatrixSourceKind.allCases {
                    try await withHarness { h in
                        let recorder = ProxyDecisionRecorder(videoBytes: videoBytes, audioBytes: audioBytes)
                        let transport = recorder.transport()
                        h.c.remoteCacheProbeTransport = transport
                        h.c.remoteCache = RemoteMediaCache(
                            root: h.root, capacity: 1 << 20, blockSize: Int64(Self.blockSize), minimumFreeSpace: 1024,
                            now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 },
                            clock: { 0 }, transport: transport)
                        h.c.configuration.httpProxy = proxySet ? proxyText : nil

                        let targetVideo = try #require(URL(string: "\(scheme)://media.example.invalid/files/video.mp4"))
                        let targetAudio = try #require(URL(string: "\(scheme)://audio.example.invalid/files/audio.m4a"))
                        let stable: URL
                        switch kind {
                        case .driveWithAuthorization, .driveWithoutAuthorization:
                            stable = Self.driveFile
                            h.c.drives = CacheDrive(stable: stable, target: targetVideo,
                                                    version: .init(size: Int64(videoBytes.count), etag: "\"matrix-v1\""),
                                                    includesAuthorization: kind == .driveWithAuthorization)
                        case .webLink:
                            stable = Self.page
                            let adapter = CachePageAdapter(page: Self.page, renditions: [targetVideo],
                                                           headers: ["Referer": Self.page.absoluteString])
                            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                                  session: .init(store: LiveSessionStore()), capabilities: .init())
                        case .webLinkWithSeparateAudio:
                            stable = Self.page
                            let adapter = CachePageAdapter(page: Self.page, renditions: [targetVideo], audioURL: targetAudio,
                                                           headers: ["Referer": Self.page.absoluteString])
                            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                                  session: .init(store: LiveSessionStore()), capabilities: .init())
                        }

                        try await h.c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
                        let route = try #require(h.c.remoteCacheRoute,
                                                 "Eligible source (\(proxySet), \(scheme), \(kind)) must route through the cache")
                        let opened = try #require(h.engine.opened.last)
                        #expect(RemoteCacheRouting.isCacheAddress(opened.url))
                        #expect(h.engine.bodies.last == videoBytes)
                        if kind == .webLinkWithSeparateAudio {
                            #expect(opened.audioURL.map(RemoteCacheRouting.isCacheAddress) == true)
                            #expect(h.engine.audioBodies.last == audioBytes)
                        }

                        let expectedDirectProxy = h.c.mpvProxy(for: route.direct, stable: MediaSource(url: stable, kind: .url))
                        let expectedProxied = proxySet && !(scheme == "http" && kind == .driveWithAuthorization)
                        #expect((!expectedDirectProxy.isEmpty) == expectedProxied,
                                "Direct mpvProxy disagrees on (\(proxySet), \(scheme), \(kind))")

                        let decisions = await recorder.decisions()
                        #expect(!decisions.isEmpty)
                        for decision in decisions {
                            if scheme == "http" && kind == .driveWithAuthorization {
                                #expect(decision.isEmptyDictionary,
                                        "Plain-HTTP Authorization (\(proxySet)) must set an empty proxy dictionary")
                                #expect(decision.httpProxyHost == nil && decision.httpsProxyHost == nil)
                            } else if proxySet {
                                #expect(decision.httpProxyHost == proxyURL.host && decision.httpProxyPort == proxyURL.port)
                                #expect(decision.httpsProxyHost == proxyURL.host && decision.httpsProxyPort == proxyURL.port)
                            } else {
                                #expect(decision.hasNoProxyDictionary,
                                        "With no proxy configured (\(scheme), \(kind)), no proxy dictionary is applied")
                            }
                        }
                        if kind == .webLinkWithSeparateAudio {
                            #expect(decisions.contains { $0.url == targetVideo })
                            #expect(decisions.contains { $0.url == targetAudio })
                        }
                        await h.closeAndRelease()
                    }
                }
            }
        }

        // Real URLSession check for HTTPS through LoopbackHTTPProxy: CONNECT tunnel is used when proxy is set (with or without Authorization).
        let origin = try CacheOrigin()
        defer { origin.stop() }
        _ = try await origin.start()
        let proxyServer = try LoopbackHTTPProxy(origin: origin)
        defer { proxyServer.stop() }
        let liveProxyURL = try await proxyServer.start()
        let liveTransport = RemoteCacheHTTPTransport.live()
        let httpsTarget = try #require(URL(string: "https://secure.example.invalid/files/video.mp4"))
        for headers in [[:], ["Authorization": "Basic fixture"]] {
            let before = proxyServer.requests.count
            _ = try? await liveTransport.open(
                RemoteCacheUpstream(url: httpsTarget, headers: headers, proxy: .override(liveProxyURL)),
                method: "HEAD", range: nil)
            #expect(proxyServer.requests.count > before)
            #expect(proxyServer.requests.last?.method == "CONNECT")
            #expect(proxyServer.requests.last?.target == "secure.example.invalid:443")
        }
    }

    @Test func proxyDecisionTableAppliesProxyPolicyToExpiredLinkRefreshes() async throws {
        let videoBytes = Self.payload(Self.seed ^ 0x71, count: 2 * 1024 + 5)
        let audioBytes = Self.payload(Self.seed ^ 0x72, count: 1024 + 11)
        let proxyText = "http://127.0.0.1:8899"
        let proxyURL = try #require(URL(string: proxyText))

        for proxySet in [false, true] {
            for scheme in ["http", "https"] {
                for kind in ProxyMatrixSourceKind.allCases {
                    try await withHarness { h in
                        let expiredVideo = try #require(URL(string: "\(scheme)://media.example.invalid/files/expired-video.mp4"))
                        let freshVideo = try #require(URL(string: "\(scheme)://media.example.invalid/files/fresh-video.mp4"))
                        let expiredAudio = try #require(URL(string: "\(scheme)://audio.example.invalid/files/expired-audio.m4a"))
                        let freshAudio = try #require(URL(string: "\(scheme)://audio.example.invalid/files/fresh-audio.m4a"))
                        let recorder = ProxyDecisionRecorder(videoBytes: videoBytes, audioBytes: audioBytes,
                                                             expiredGetURLs: [expiredVideo, expiredAudio])
                        let transport = recorder.transport()
                        h.c.remoteCacheProbeTransport = transport
                        h.c.remoteCache = RemoteMediaCache(
                            root: h.root, capacity: 1 << 20, blockSize: Int64(Self.blockSize), minimumFreeSpace: 1024,
                            now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 },
                            clock: { 0 }, transport: transport)
                        h.c.configuration.httpProxy = proxySet ? proxyText : nil

                        let stable: URL
                        switch kind {
                        case .driveWithAuthorization, .driveWithoutAuthorization:
                            stable = Self.driveFile
                            h.c.drives = CacheDrive(stable: stable, target: expiredVideo,
                                                    version: .init(size: Int64(videoBytes.count), etag: "\"matrix-refresh-v1\""),
                                                    refreshed: freshVideo,
                                                    includesAuthorization: kind == .driveWithAuthorization)
                        case .webLink:
                            stable = Self.page
                            let adapter = CachePageAdapter(page: Self.page, renditions: [expiredVideo, freshVideo],
                                                           headers: ["Referer": Self.page.absoluteString])
                            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                                  session: .init(store: LiveSessionStore()), capabilities: .init())
                        case .webLinkWithSeparateAudio:
                            stable = Self.page
                            // Web video open + video refresh + audio refresh each call fetchStreams once:
                            // request 0 returns expired URLs; requests 1+ return fresh URLs.
                            let adapter = CachePageAdapter(page: Self.page,
                                                           renditions: [expiredVideo, freshVideo],
                                                           audioRenditions: [expiredAudio, freshAudio],
                                                           headers: ["Referer": Self.page.absoluteString])
                            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                                  session: .init(store: LiveSessionStore()), capabilities: .init())
                        }

                        try await h.c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
                        let opened = try #require(h.engine.opened.last)
                        #expect(RemoteCacheRouting.isCacheAddress(opened.url))
                        #expect(h.engine.bodies.last == videoBytes)
                        if kind == .webLinkWithSeparateAudio {
                            #expect(opened.audioURL.map(RemoteCacheRouting.isCacheAddress) == true)
                            #expect(h.engine.audioBodies.last == audioBytes)
                        }

                        let decisions = await recorder.decisions()
                        let refreshedVideoDecisions = decisions.filter { $0.url == freshVideo && $0.method == "GET" }
                        #expect(!refreshedVideoDecisions.isEmpty,
                                "Expired link (\(proxySet), \(scheme), \(kind)) must fetch the refreshed video URL")
                        var refreshedDecisions = refreshedVideoDecisions
                        if kind == .webLinkWithSeparateAudio {
                            let refreshedAudioDecisions = decisions.filter { $0.url == freshAudio && $0.method == "GET" }
                            #expect(!refreshedAudioDecisions.isEmpty,
                                    "Expired separate audio (\(proxySet), \(scheme)) must fetch the refreshed audio URL")
                            refreshedDecisions.append(contentsOf: refreshedAudioDecisions)
                        }
                        for decision in refreshedDecisions {
                            if scheme == "http" && kind == .driveWithAuthorization {
                                #expect(decision.isEmptyDictionary,
                                        "Refreshed plain-HTTP Authorization (\(proxySet)) must set an empty proxy dictionary")
                                #expect(decision.httpProxyHost == nil && decision.httpsProxyHost == nil)
                            } else if proxySet {
                                #expect(decision.httpProxyHost == proxyURL.host && decision.httpProxyPort == proxyURL.port,
                                        "Refreshed upstream (\(scheme), \(kind)) must preserve the configured HTTP proxy")
                                #expect(decision.httpsProxyHost == proxyURL.host && decision.httpsProxyPort == proxyURL.port)
                            } else {
                                #expect(decision.hasNoProxyDictionary,
                                        "Refreshed upstream with no proxy configured (\(scheme), \(kind)) must leave proxy nil")
                            }
                        }
                        await h.closeAndRelease()
                    }
                }
            }
        }
    }

    @Test func uncachedSeparateAudioPlaysDirectlyWithConfiguredMPVProxyOnOpenAndQualitySwitch() async throws {
        try await withHarness { h in
            let video720 = Self.payload(0x71)
            let audio720 = Self.payload(0x72, count: 1500)
            let video360 = Self.payload(0x73, count: 2048 + 9)
            let audioUncached = Self.payload(0x74, count: 1200)
            h.origin.put("/cdn/v720.mp4", video720, contentType: "video/mp4")
            h.origin.put("/cdn/a720.m4a", audio720, contentType: "audio/mp4")
            h.origin.put("/cdn/v360.mp4", video360, contentType: "video/mp4")
            h.origin.put("/cdn/a-nolength.m4a", audioUncached, sendsLength: false, contentType: "audio/mp4")
            h.origin.put("/cdn/a-encoded.m4a", audioUncached, contentEncoding: "br", contentType: "audio/mp4")

            let url720Video = h.base.appendingPathComponent("cdn/v720.mp4")
            let url720Audio = h.base.appendingPathComponent("cdn/a720.m4a")
            let url360Video = h.base.appendingPathComponent("cdn/v360.mp4")
            let urlNoLengthAudio = h.base.appendingPathComponent("cdn/a-nolength.m4a")
            let urlEncodedAudio = h.base.appendingPathComponent("cdn/a-encoded.m4a")
            let proxy = "http://127.0.0.1:7890"

            // 1. Open path with proxy configured: separate audio without length or with Content-Encoding plays the whole item directly with proxy.
            let cache = try #require(h.c.remoteCache)
            let routesBefore = RemoteCacheHTTPServer.shared.routeCount
            h.c.configuration.httpProxy = proxy
            for (index, uncachedAudioURL) in [urlNoLengthAudio, urlEncodedAudio].enumerated() {
                let pageURL = try #require(URL(string: "https://video.example.invalid/watch?v=s11-open-\(index)"))
                let stable = MediaSource(url: pageURL, kind: .url)
                let openAdapter = CachePageAdapter(page: pageURL, renditions: [url720Video], audioURL: uncachedAudioURL)
                h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [openAdapter]),
                                                      session: .init(store: LiveSessionStore()), capabilities: .init())
                try await h.c.open(.init(source: .url(pageURL), autoplay: false, enginePreference: .mpv))
                await h.c.waitForRemoteCacheReleases()
                #expect(await cache.registrationCount() == 0,
                        "S11 open fallback (\(index)) must release the main URL it had registered before audio registration failed")
                #expect(RemoteCacheHTTPServer.shared.routeCount == routesBefore,
                        "S11 open fallback (\(index)) must leave zero leaked routes on the loopback server")
                let opened = try #require(h.engine.opened.last)
                #expect(h.c.remoteCacheRoute == nil,
                        "Item with uncacheable separate audio and non-empty direct proxy must bypass cache entirely")
                #expect(opened.url == url720Video)
                #expect(opened.audioURL == uncachedAudioURL)
                #expect(h.c.mpvProxy(for: opened, stable: stable) == proxy,
                        "Direct playback of video + uncached separate audio must apply the configured mpv proxy")
                #expect(h.engine.bodies.last == video720)
                #expect(h.engine.audioBodies.last == audioUncached)
                await h.closeAndRelease()
            }

            // Without a proxy configured, video still caches while uncacheable separate audio remains direct.
            h.c.configuration.httpProxy = nil
            let noProxyPage = try #require(URL(string: "https://video.example.invalid/watch?v=s11-noproxy"))
            let noProxyStable = MediaSource(url: noProxyPage, kind: .url)
            let noProxyAdapter = CachePageAdapter(page: noProxyPage, renditions: [url720Video], audioURL: urlNoLengthAudio)
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [noProxyAdapter]),
                                                  session: .init(store: LiveSessionStore()), capabilities: .init())
            try await h.c.open(.init(source: .url(noProxyPage), autoplay: false, enginePreference: .mpv))
            let noProxyOpened = try #require(h.engine.opened.last)
            #expect(RemoteCacheRouting.isCacheAddress(noProxyOpened.url))
            #expect(noProxyOpened.audioURL == urlNoLengthAudio)
            #expect(h.c.mpvProxy(for: noProxyOpened, stable: noProxyStable) == "")
            await h.closeAndRelease()

            // 2. Quality-switch path with proxy configured: 720p (cached video + audio) -> 360p (uncacheable audio) switches whole item to direct with proxy.
            h.c.configuration.httpProxy = proxy
            let switchPage = try #require(URL(string: "https://video.example.invalid/watch?v=s11-switch"))
            let switchStable = MediaSource(url: switchPage, kind: .url)
            let candidate360 = LiveStreamCandidate(id: "fixture.360", variantID: "fixture.360", label: "360p",
                                                   url: url360Video, audioURL: urlNoLengthAudio,
                                                   transport: .http, container: "mp4", lineID: "fixture", height: 360)
            let switchAdapter = CachePageAdapter(page: switchPage, renditions: [url720Video], audioURL: url720Audio,
                                                 extraCandidates: [candidate360])
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [switchAdapter]),
                                                  session: .init(store: LiveSessionStore()), capabilities: .init())
            try await h.c.open(.init(source: .url(switchPage), autoplay: false, enginePreference: .mpv))
            let route720 = try #require(h.c.remoteCacheRoute)
            let local720Video = route720.source.url
            let local720Audio = try #require(route720.source.audioURL)
            #expect(RemoteCacheRouting.isCacheAddress(local720Video))
            #expect(RemoteCacheRouting.isCacheAddress(local720Audio))

            var switched: [LiveStreamCandidate] = []
            h.c.scriptedWebCandidateLoad = { candidate in
                switched.append(candidate)
                let v = try await Self.read(candidate.url, range: nil)
                guard v.status == 200 || v.status == 206 else {
                    throw FlayerError(category: .network, message: "Scripted switch video read failed")
                }
                if let audio = candidate.audioURL {
                    let a = try await Self.read(audio, range: nil)
                    guard a.status == 200 || a.status == 206 else {
                        throw FlayerError(category: .network, message: "Scripted switch audio read failed")
                    }
                }
            }
            try await h.c.selectWebQuality("360p")
            await h.c.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0,
                    "S11 quality-switch fallback must release both the old 720p route and the aborted 360p main registration")
            #expect(RemoteCacheHTTPServer.shared.routeCount == routesBefore,
                    "S11 quality-switch fallback must leave zero leaked routes on the loopback server")
            #expect(switched.count == 1)
            let loaded360 = try #require(switched.last)
            #expect(loaded360.url == url360Video)
            #expect(loaded360.audioURL == urlNoLengthAudio)
            #expect(h.c.remoteCacheRoute == nil)
            var candidate360Source = MediaSource(url: loaded360.url, kind: .url)
            candidate360Source.audioURL = loaded360.audioURL
            #expect(h.c.mpvProxy(for: candidate360Source, stable: switchStable) == proxy,
                    "Quality switch to rendition with uncacheable separate audio must load directly with the configured proxy")
            #expect(try await Self.read(local720Video, range: "bytes=0-15").status == 404)
            #expect(try await Self.read(local720Audio, range: "bytes=0-15").status == 404)
            await h.closeAndRelease()
        }
    }

    @Test func aStartThatFailsThroughTheCachePlaysTheDirectSource() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            let direct = h.base.appendingPathComponent("files/clip.mkv")
            h.origin.put("/files/clip.mkv", bytes, etag: "\"direct-v1\"")
            h.engine.failsThroughCache = true
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            #expect(h.engine.opened.count == 2)
            #expect(RemoteCacheRouting.isCacheAddress(h.engine.opened[0].url))
            #expect(h.engine.opened[1].url == direct)
            #expect(h.c.remoteCacheRoute == nil)
            #expect(h.c.remoteCacheStatus.isActive == false)
            #expect(h.c.item.stage == .ready)
            await h.closeAndRelease()

            // A cache switched off in Settings: the direct source at once.
            h.engine.failsThroughCache = false
            await h.c.configureRemoteCache(enabled: false, capacity: 1 << 20)?.value
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            #expect(h.engine.opened.last?.url == direct)
            await h.closeAndRelease()
        }
    }

    @Test func manifestsUnknownLengthsAndMissingValidatorsPlayDirectly() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/hls/master.m3u8", Data("#EXTM3U\n".utf8), etag: "\"m\"", contentType: "application/vnd.apple.mpegurl")
            h.origin.put("/dash/manifest.mpd", Data("<MPD/>".utf8), etag: "\"d\"", contentType: "application/dash+xml")
            // A media-like URL whose server responds with an HLS MIME type: rejected by MIME type after HEAD probe.
            h.origin.put("/stream/manifest.mp4", Data("#EXTM3U\n".utf8), etag: "\"e\"", contentType: "application/vnd.apple.mpegurl")
            h.origin.put("/files/unknown-length.mkv", bytes, etag: "\"u\"", sendsLength: false)
            h.origin.put("/files/no-validator.mkv", bytes)
            for path in ["hls/master.m3u8", "dash/manifest.mpd", "stream/manifest.mp4",
                         "files/unknown-length.mkv", "files/no-validator.mkv"] {
                let url = h.base.appendingPathComponent(path)
                try await h.c.open(.init(source: .url(url), autoplay: false))
                #expect(h.engine.opened.last?.url == url, "\(path) must play directly")
                #expect(h.c.remoteCacheRoute == nil)
                await h.closeAndRelease()
            }
            for manifestPath in ["/hls/master.m3u8", "/dash/manifest.mpd"] {
                let reqs = h.origin.requests.filter { $0.path == manifestPath }
                #expect(reqs.count == 1 && reqs[0].method == "GET" && reqs[0].header("range") == nil,
                        "Manifest \(manifestPath) must bypass without any HEAD or ranged probe")
            }
            #expect(h.origin.requests.contains { $0.path == "/stream/manifest.mp4" && $0.method == "HEAD" },
                    "Manifest disguised under a media extension is rejected by MIME type after probe")
            #expect(try h.cacheFiles().isEmpty)
        }
    }

    // MARK: Expired links

    @Test func review63RenewalMustNotSpliceAReplacementIntoAnOpenDriveRoute() async throws {
        try await withHarness { h in
            let old = Self.payload(), replacement = Self.payload(Self.seed ^ 0x63)
            h.origin.put("/drive/expired.mkv", old, forbidden: true)
            h.origin.put("/drive/new.mkv", replacement)
            let drive = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/expired.mkv"),
                                   version: .init(size: Int64(old.count), etag: "\"original\""),
                                   refreshed: h.base.appendingPathComponent("drive/new.mkv"))
            h.c.drives = drive
            h.engine.reads = false
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            let route = try #require(h.c.remoteCacheRoute)
            drive.setVersion(.init(size: Int64(replacement.count), etag: "\"replacement\""))
            let reply = try await Self.read(route.source.url, range: "bytes=1024-2047")
            #expect(reply.status >= 400 && reply.body.isEmpty)
            #expect(!h.origin.requests.contains { $0.path == "/drive/new.mkv" && $0.method == "GET" })
            #expect(await route.cache.coveredRanges(for: route.identity).isEmpty)
            await h.closeAndRelease()

            // Only a new registration may use the new version, and it must remain playable.
            h.engine.reads = true
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.c.remoteCacheRoute?.identity != route.identity)
            #expect(h.engine.bodies.last == replacement)
            await h.closeAndRelease()
        }
    }

    @Test func anExpiredDriveLinkIsResolvedAgainForTheSameVersion() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/fresh.mkv", bytes)
            h.origin.put("/drive/expired.mkv", bytes, forbidden: true)
            let drive = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/expired.mkv"),
                                   version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""),
                                   refreshed: h.base.appendingPathComponent("drive/fresh.mkv"))
            h.c.drives = drive
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.engine.bodies.last == bytes, "seed: \(Self.seed)")
            #expect(drive.resolutions == 2, "One resolution for the open, one refresh after the 403")
            #expect(h.origin.requests.contains { $0.path == "/drive/fresh.mkv" && $0.method == "GET" })
            await h.closeAndRelease()
        }
    }

    @Test func anExpiredLinkVideoIsResolvedAgainForTheSameFormat() async throws {
        try await withHarness { h in
            let bytes = Self.payload(Self.seed ^ 9)
            // The first address answers HEAD (the open's probe) but refuses the body: it expired after the open.
            h.origin.put("/cdn/expired.mp4", bytes, forbidden: true, headAllowed: true)
            h.origin.put("/cdn/fresh.mp4", bytes)
            let adapter = CachePageAdapter(page: Self.page, renditions: [h.base.appendingPathComponent("cdn/expired.mp4"),
                                                                        h.base.appendingPathComponent("cdn/fresh.mp4")])
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: LiveSessionStore()),
                                                  capabilities: .init())
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            #expect(h.engine.bodies.last == bytes, "seed: \(Self.seed ^ 9)")
            #expect(await adapter.streamRequests == 2)
            await h.closeAndRelease()
        }
    }

    // MARK: Hover pictures

    @Test func hoverPicturesComeOnlyFromCachedBytesOfTheCurrentItem() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.origin.put("/drive/other.mkv", bytes)
            h.c.thumbnails = PlaybackThumbnailService(generate: { url, time, _ in
                // Second n of the fixture is block n: a picture only when the whole block arrives.
                let start = Int(time) * RemoteCacheWiringTests.blockSize
                guard let response = try? await RemoteCacheWiringTests.read(url, range: "bytes=\(start)-\(start + RemoteCacheWiringTests.blockSize - 1)"),
                      response.body.count == RemoteCacheWiringTests.blockSize else { return nil }
                return RemoteCacheWiringTests.picture()
            })
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""),
                                    other: (Self.otherDriveFile, h.base.appendingPathComponent("drive/other.mkv")))
            h.engine.readRange = "bytes=0-2047"
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.c.remoteCacheThumbnailsAvailable)
            h.c.model.duration = 5
            // Missing last block: N17 gates thumbnail requests before contacting PlaybackThumbnailService.
            let getsBeforeTail = h.origin.gets
            #expect(await h.c.thumbnail(at: 0.4, maxPixelWidth: 160) == nil, "Missing last block must suppress thumbnail requests")
            #expect(h.origin.gets == getsBeforeTail)

            // Cache the final block (container tail index) so head + tail are present, leaving middle blocks uncached.
            let route = try #require(h.c.remoteCacheRoute)
            let lastBlockStart = Int64((bytes.count - 1) / Self.blockSize * Self.blockSize)
            #expect(await route.cache.prefetch(lastBlockStart..<Int64(bytes.count), for: route.identity))
            let gets = h.origin.gets
            #expect(await h.c.thumbnail(at: 0.4, maxPixelWidth: 160) != nil)
            #expect(await h.c.thumbnail(at: 1, maxPixelWidth: 160) != nil)
            #expect(await h.c.thumbnail(at: 3, maxPixelWidth: 160) == nil, "An uncached position gives no picture")
            #expect(h.origin.gets == gets, "A hover picture never fetches from the network")

            h.engine.readRange = nil
            h.engine.reads = false
            try await h.c.open(.init(source: .url(Self.otherDriveFile), autoplay: false))
            #expect(await h.c.thumbnail(at: 0.4, maxPixelWidth: 160) == nil, "Never the picture of the item before")
            #expect(h.origin.gets == gets)
            await h.closeAndRelease()
            #expect(await h.c.thumbnail(at: 0.4, maxPixelWidth: 160) == nil)
        }
    }

    // MARK: Status for the interface

    @Test func cacheStatusFollowsTheCurrentItem() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            let route = try #require(h.c.remoteCacheRoute)
            try #require(await route.cache.coveredRanges(for: route.identity) == [0..<Int64(bytes.count)])
            let status = h.c.remoteCacheStatus
            while status.fractionCached < 1 {
                let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                withObservationTracking {
                    _ = status.fractionCached
                } onChange: {
                    change.yield(())
                    change.finish()
                }
                var updates = changes.makeAsyncIterator()
                _ = await updates.next()
            }
            #expect(status.fractionCached == 1)
            #expect(status.coveredRanges == [0..<Int64(bytes.count)])
            #expect(status.totalLength == Int64(bytes.count))
            let times = status.timeRanges(duration: 100)
            #expect(times.count == 1 && times.first?.lowerBound == 0 && abs((times.first?.upperBound ?? 0) - 100) < 1e-9)
            await h.closeAndRelease()
            #expect(status.isActive == false)
            #expect(status.coveredRanges.isEmpty)
        }
    }

    @Test func mergingBufferedAndCachedRangesJoinsOverlaps() {
        let merged = RemoteCacheItemStatus.merged([10...20, 50...60], [0...5, 18...30, 60...61, 90...95])
        #expect(merged == [0...5, 10...30, 50...61, 90...95])
        #expect(RemoteCacheItemStatus.timeRanges([0..<50, 75..<100], totalLength: 100, duration: 10) == [0...5, 7.5...10])
        #expect(RemoteCacheItemStatus.timeRanges([0..<50], totalLength: nil, duration: 10).isEmpty)
    }

    // MARK: Settings

    @Test func capAndSwitchChangesReachTheRunningCache() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            await h.closeAndRelease()
            #expect(await h.c.remoteCache?.usage() == Int64(bytes.count))
            await h.c.configureRemoteCache(enabled: true, capacity: 2048)?.value
            #expect(await h.c.remoteCache?.usage() == 0, "A smaller cap evicts the unused entry")
            h.c.configureRemoteCache(enabled: false, capacity: 1 << 20)
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect(h.engine.opened.last?.url == h.base.appendingPathComponent("drive/film.mkv"))
            await h.closeAndRelease()
        }
    }

    @Test func thePreferencesStoreAppliesTheCacheSettingsToThePlayer() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            let file = h.folder.appendingPathComponent("preferences.json")
            try Data(#"{"version": 1, "persistHistory": true}"#.utf8).write(to: file)
            let store = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore([:]),
                                               endMediaServerSession: { _, _, _ in })
            #expect(store.value.remoteCacheEnabled)
            #expect(store.value.remoteCacheCapacity == 8 * 1024 * 1024 * 1024)
            let session = FlayerSession(controller: h.c)
            store.attach(to: session)
            await h.c.remoteCacheControlTask?.value
            let cache = try #require(h.c.remoteCache)
            let model = RemoteCacheSettingsModel(preferences: store, cache: { [weak c = h.c] in c?.remoteCache })
            // Cache one video so we can prove cap changes and clear() apply to the live store.
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            await h.closeAndRelease()
            await model.refresh()
            #expect(model.usageSummary.used == Int64(bytes.count) && model.usageSummary.videos == 1 && !model.isBusy)

            // Back-to-back changes are serialized in FIFO order: no yield loop, no race.
            model.isEnabled = false
            await h.c.remoteCacheControlTask?.value
            #expect(await cache.isEnabled == false)
            model.isEnabled = true
            model.capacityBytes = 4096
            await h.c.remoteCacheControlTask?.value
            #expect(await cache.isEnabled)
            #expect(await cache.usage() == 0, "The 4096-byte cap evicted the \(bytes.count)-byte entry in FIFO order")
            let saved = try JSONDecoder().decode(FlayerPreferences.self, from: Data(contentsOf: file))
            #expect(saved.remoteCacheCapacity == 4096)
            #expect(saved.remoteCacheEnabled)
            await model.refresh()
            #expect(model.usageSummary.used == 0 && model.usageSummary.videos == 0 && model.usageSummary.capacity == 4096)

            // Re-cache under a larger cap and prove model.clear() empties the store and refreshes usage.
            model.capacityBytes = 1 << 20
            await h.c.remoteCacheControlTask?.value
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            await h.closeAndRelease()
            await model.refresh()
            #expect(model.usageSummary.videos == 1)
            await model.clear()
            #expect(!model.isBusy && model.usageSummary.used == 0 && model.usageSummary.videos == 0)
            withExtendedLifetime(session) {}
        }
    }

    // MARK: Concurrency, cancellation, AirPlay, separate audio, quality switch, clear history

    @Test func closingAnItemUnregistersItsAdoptedCacheRoute() async throws {
        try await withHarness { h in
            let direct = h.base.appendingPathComponent("files/close.mkv")
            h.origin.put("/files/close.mkv", Self.payload(), etag: "\"close-v1\"")
            try await h.c.open(.init(source: .url(direct), autoplay: false))
            let local = try #require(h.c.remoteCacheRoute?.source.url)
            #expect(try await Self.read(local, range: "bytes=0-15").status == 206)

            await h.closeAndRelease()
            #expect(try await Self.read(local, range: "bytes=0-15").status == 404)
        }
    }

    @Test func cancellingAnOpenAfterAdoptionUnregistersItsCurrentAndPreviousRoutes() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            let request = FlayerOpenRequest(source: .url(Self.driveFile), autoplay: false)
            try await h.c.open(request)
            let previous = try #require(h.c.remoteCacheRoute?.source.url)
            var adopted: URL?
            // The last point before the open is accepted: the route is adopted and cancelOpen still owns the open task.
            h.c.willCommitOpen = {
                adopted = h.c.remoteCacheRoute?.source.url
                #expect(h.c.hasOpenInFlight)
                h.c.cancelOpen()
            }
            defer { h.c.willCommitOpen = nil }
            await #expect(throws: CancellationError.self) { try await h.c.open(request) }
            await h.c.waitForRemoteCacheReleases()

            let cancelled = try #require(adopted)
            #expect(cancelled != previous)
            #expect(h.c.remoteCacheRoute == nil)
            #expect(try await Self.read(previous, range: "bytes=0-15").status == 404)
            #expect(try await Self.read(cancelled, range: "bytes=0-15").status == 404)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAnOpenInFlightReleasesItsCacheRoute() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            let gate = OpenGate()
            h.engine.reads = false
            h.engine.onOpen = { _ in await gate.pause() }

            let opening = Task { try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false)) }
            await gate.waitUntilPaused()
            let registered = try #require(h.engine.opened.first).url
            #expect(RemoteCacheRouting.isCacheAddress(registered))

            h.c.cancelOpen()
            await gate.resume()
            do {
                try await opening.value
                Issue.record("Cancelled open must throw")
            } catch let error as FlayerError {
                #expect(error.category == .cancelled)
            } catch is CancellationError {}
            await h.c.waitForRemoteCacheReleases()
            #expect(h.c.remoteCacheRoute == nil)
            #expect(h.c.remoteCacheStatus.isActive == false)
            let response = try await Self.read(registered, range: "bytes=0-15")
            #expect(response.status == 404, "The cancelled open's loopback route must be unregistered")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondOpenSupersedesTheFirstWithoutLeakingItsCacheRoute() async throws {
        try await withHarness { h in
            let firstBytes = Self.payload(Self.seed)
            let secondBytes = Self.payload(Self.seed ^ 0x55)
            h.origin.put("/drive/film.mkv", firstBytes)
            h.origin.put("/drive/other.mkv", secondBytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(firstBytes.count), etag: "\"drive-v1\""),
                                    other: (Self.otherDriveFile, h.base.appendingPathComponent("drive/other.mkv")))
            let gate = OpenGate()
            var pausedFirst = false
            h.engine.onOpen = { _ in
                if !pausedFirst {
                    pausedFirst = true
                    await gate.pause()
                    try Task.checkCancellation()
                }
            }

            let firstOpen = Task { try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false)) }
            await gate.waitUntilPaused()
            let firstLocal = try #require(h.engine.opened.first).url
            #expect(RemoteCacheRouting.isCacheAddress(firstLocal))

            try await h.c.open(.init(source: .url(Self.otherDriveFile), autoplay: false))
            await gate.resume()
            await #expect(throws: CancellationError.self) { try await firstOpen.value }
            await h.c.waitForRemoteCacheReleases()

            let secondLocal = try #require(h.c.remoteCacheRoute?.source.url)
            #expect(RemoteCacheRouting.isCacheAddress(secondLocal) && secondLocal != firstLocal)
            #expect(h.c.remoteCacheStatus.generation == h.c.generation)
            #expect(try await Self.read(firstLocal, range: "bytes=0-15").status == 404,
                    "The superseded open's route must be released")
            let secondRead = try await Self.read(secondLocal, range: nil)
            #expect(secondRead.status == 200 && secondRead.body == secondBytes)
            await h.closeAndRelease()
        }
    }

    @Test func clearingHistoryThroughHomeServiceEmptiesTheByteCacheAndRemoteThumbnails() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""))
            h.c.thumbnails = PlaybackThumbnailService(generate: { url, time, _ in
                let start = Int(time) * RemoteCacheWiringTests.blockSize
                guard let response = try? await RemoteCacheWiringTests.read(url, range: "bytes=\(start)-\(start + RemoteCacheWiringTests.blockSize - 1)"),
                      response.body.count == RemoteCacheWiringTests.blockSize else { return nil }
                return RemoteCacheWiringTests.picture()
            })
            let session = FlayerSession(controller: h.c)
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            #expect((await h.c.remoteCache?.usage() ?? 0) > 0)
            #expect(await h.c.thumbnail(at: 0.4, maxPixelWidth: 160) != nil)
            #expect(try !h.cacheFiles().isEmpty)

            session.home.clearPlayHistory()
            await h.c.remoteCacheControlTask?.value
            #expect(await h.c.remoteCache?.usage() == 0)
            #expect(try h.cacheFiles().isEmpty)
            #expect(await h.c.thumbnail(at: 0.4, maxPixelWidth: 160) == nil,
                    "In-memory remote hover pictures must be cleared along with the byte cache")
            withExtendedLifetime(session) {}
            await h.closeAndRelease()
        }
    }

    @Test func airPlayIntendedBypassesTheCacheOnAVFoundation() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            let direct = h.base.appendingPathComponent("files/clip.mp4")
            h.origin.put("/files/clip.mp4", bytes, etag: "\"ap-v1\"", contentType: "video/mp4")
            // Simulate AirPlay video having been active on the previous item: route.willOpen() clears
            // externalPlaybackActive at open start, so airPlayIntended is what must keep the loopback off.
            h.c.route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true, isPlaying: true)
            #expect(h.c.route.airPlayIntended)
            try await h.c.open(.init(source: .url(direct), autoplay: false, enginePreference: .avfoundation))
            #expect(h.engine.opened.last?.url == direct, "AirPlay receivers cannot reach 127.0.0.1")
            #expect(h.c.remoteCacheRoute == nil)
            await h.closeAndRelease()
        }
    }

    @Test func startingAirPlayDuringCachedAVFoundationPlaybackReopensDirectlyAtTheCurrentPosition() async throws {
        try await withHarness { h in
            let direct = h.base.appendingPathComponent("files/airplay.mp4")
            h.origin.put("/files/airplay.mp4", Self.payload(), etag: "\"ap-v1\"", contentType: "video/mp4")
            try await h.c.open(.init(source: .url(direct), autoplay: true, enginePreference: .avfoundation))
            let local = try #require(h.c.remoteCacheRoute?.source.url)
            #expect(h.engine.opened.last?.url == local)
            h.c.model.position = 17.5

            let reopening = try #require(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: true, isPlaying: true))
            #expect(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: true, isPlaying: true) == nil)
            await reopening.value
            await h.c.waitForRemoteCacheReleases()

            #expect(h.engine.opened.count == 2)
            #expect(h.engine.opened.last?.url == direct)
            #expect(h.engine.opened.last?.startPosition == 17.5)
            #expect(h.c.lastOpenRequest?.autoplay == true)
            #expect(h.c.model.engine == .avfoundation)
            #expect(h.c.remoteCacheRoute == nil)
            #expect(try await Self.read(local, range: "bytes=0-15").status == 404)
        }
    }

    @Test func aWebVideoWithSeparateAudioCachesBothStreamsAndReopensWithoutBodyRequests() async throws {
        try await withHarness { h in
            let videoBytes = Self.payload(Self.seed ^ 0x11)
            let audioBytes = Self.payload(Self.seed ^ 0x22, count: 3 * 1024 + 13)
            h.origin.put("/cdn/video.mp4", videoBytes, contentType: "video/mp4")
            h.origin.put("/cdn/audio.m4a", audioBytes, contentType: "audio/mp4")
            let adapter = CachePageAdapter(page: Self.page, renditions: [h.base.appendingPathComponent("cdn/video.mp4")],
                                           audioURL: h.base.appendingPathComponent("cdn/audio.m4a"),
                                           headers: ["Referer": Self.page.absoluteString])
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: LiveSessionStore()),
                                                  capabilities: .init())
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            let first = try #require(h.engine.opened.last)
            #expect(RemoteCacheRouting.isCacheAddress(first.url))
            #expect(first.audioURL.map(RemoteCacheRouting.isCacheAddress) == true)
            #expect(first.headers.isEmpty, "Proxy holds headers when both video and audio are cached")
            #expect(h.engine.bodies.last == videoBytes)
            #expect(h.engine.audioBodies.last == audioBytes)
            await h.closeAndRelease()

            let getsBefore = h.origin.gets
            #expect(getsBefore > 0)
            h.c.remoteCache = h.makeCache()
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            #expect(h.engine.bodies.last == videoBytes)
            #expect(h.engine.audioBodies.last == audioBytes)
            #expect(h.origin.gets == getsBefore, "Reopening separate video + audio on a new cache makes zero body requests")
            await h.closeAndRelease()
        }
    }

    @Test func webQualitySwitchRoutesThroughCacheFallsBackToDirectAndRespectsMPVProxy() async throws {
        try await withHarness { h in
            let bytes720 = Self.payload(Self.seed ^ 0x31)
            let bytes360 = Self.payload(Self.seed ^ 0x32, count: 3 * 1024 + 5)
            let url720 = h.base.appendingPathComponent("cdn/720.mp4")
            let url360 = h.base.appendingPathComponent("cdn/360.mp4")
            h.origin.put("/cdn/720.mp4", bytes720, contentType: "video/mp4")
            h.origin.put("/cdn/360.mp4", bytes360, contentType: "video/mp4")
            let c360 = LiveStreamCandidate(id: "fixture.360", variantID: "fixture.360", label: "360p", url: url360,
                                           transport: .http, container: "mp4", lineID: "fixture", height: 360)
            let adapter = CachePageAdapter(page: Self.page, renditions: [url720], extraCandidates: [c360])
            h.c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: LiveSessionStore()),
                                                  capabilities: .init())
            try await h.c.open(.init(source: .url(Self.page), autoplay: false, enginePreference: .mpv))
            let route720 = try #require(h.c.remoteCacheRoute)
            let local720 = route720.source.url
            #expect(RemoteCacheRouting.isCacheAddress(local720))

            // Verify mpvProxy never routes cache loopback addresses through an HTTP proxy, while direct URLs keep it.
            h.c.configuration.httpProxy = "http://127.0.0.1:9999"
            #expect(h.c.mpvProxy(for: route720.source, stable: MediaSource(url: Self.page, kind: .url)) == "")
            #expect(h.c.mpvProxy(for: route720.direct, stable: MediaSource(url: Self.page, kind: .url)) == "http://127.0.0.1:9999")

            // Quality switch 720p -> 360p routes through the cache and releases 720p's registration.
            var switched: [LiveStreamCandidate] = []
            var failCachedSwitch = false
            h.c.scriptedWebCandidateLoad = { candidate in
                switched.append(candidate)
                if failCachedSwitch, RemoteCacheRouting.isCacheAddress(candidate.url) {
                    throw FlayerError(category: .network, message: "Scripted cache switch failure")
                }
                let response = try await Self.read(candidate.url, range: nil)
                guard response.status == 200 || response.status == 206 else {
                    throw FlayerError(category: .network, message: "Scripted candidate read failed")
                }
            }
            try await h.c.selectWebQuality("360p")
            await h.c.waitForRemoteCacheReleases()
            let local360 = try #require(switched.last).url
            #expect(RemoteCacheRouting.isCacheAddress(local360) && local360 != local720)
            #expect(h.c.remoteCacheRoute?.source.url == local360)
            #expect(try await Self.read(local720, range: "bytes=0-15").status == 404,
                    "Previous rendition's loopback registration must be released on quality switch")

            // Quality switch 360p -> 720p whose cached start fails must release its route and fall back to direct.
            failCachedSwitch = true
            switched.removeAll()
            try await h.c.selectWebQuality("720p")
            await h.c.waitForRemoteCacheReleases()
            try #require(switched.count == 2)
            #expect(RemoteCacheRouting.isCacheAddress(switched[0].url))
            #expect(switched[1].url == url720, "Failed cached quality switch must fall back to the direct rendition URL")
            #expect(h.c.remoteCacheRoute == nil)
            #expect(try await Self.read(switched[0].url, range: "bytes=0-15").status == 404)
            #expect(try await Self.read(local360, range: "bytes=0-15").status == 404)
            await h.closeAndRelease()
        }
    }

    @Test func transcriptionCacheRouteRejectsAStaleItemGeneration() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            h.origin.put("/drive/film.mkv", bytes)
            h.origin.put("/drive/other.mkv", bytes)
            h.c.drives = CacheDrive(stable: Self.driveFile, target: h.base.appendingPathComponent("drive/film.mkv"),
                                    version: .init(size: Int64(bytes.count), etag: "\"drive-v1\""),
                                    other: (Self.otherDriveFile, h.base.appendingPathComponent("drive/other.mkv")))
            try await h.c.open(.init(source: .url(Self.driveFile), autoplay: false))
            let firstGeneration = h.c.generation
            try await h.c.open(.init(source: .url(Self.otherDriveFile), autoplay: false))
            let secondGeneration = h.c.generation
            #expect(firstGeneration != secondGeneration)
            let media = MediaSource(url: h.base.appendingPathComponent("drive/film.mkv"), kind: .url)
            let stale = await h.c.transcriptionCacheRoute(for: media, expectedGeneration: firstGeneration)
            #expect(stale == nil,
                    "A stale transcription must never borrow the newly opened item's cache route")
            let currentRoute = await h.c.transcriptionCacheRoute(for: media, expectedGeneration: secondGeneration)
            let current = try #require(currentRoute)
            #expect(current.descriptor.options.priority == .background)
            #expect(current.descriptor.identity == h.c.remoteCacheRoute?.identity)
            await h.closeAndRelease()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func openWaitsForPendingCacheControlChainBeforeDecidingRoute() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            let direct = h.base.appendingPathComponent("files/gated-control.mkv")
            h.origin.put("/files/gated-control.mkv", bytes, etag: "\"control-v1\"")

            // 1. Cache starts off; configureRemoteCache(enabled: true) is queued behind a held control gate.
            // Without awaiting remoteCacheControlTask, makeRemoteCacheRoute sees isEnabled == false at once and skips the cache.
            await h.c.configureRemoteCache(enabled: false, capacity: 1 << 20)?.value
            #expect(await h.c.remoteCache?.isEnabled == false)
            let enableGate = OpenGate()
            h.c.enqueueRemoteCacheControl { _ in await enableGate.pause() }
            await enableGate.waitUntilPaused()
            h.c.configureRemoteCache(enabled: true, capacity: 1 << 20)
            #expect(await h.c.remoteCache?.isEnabled == false)

            let firstOpen = Task { try await h.c.open(.init(source: .url(direct), autoplay: false)) }
            while h.c.model.phase != .opening(.startingPlayback) {
                let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                withObservationTracking { _ = h.c.model.phase } onChange: { change.yield(()); change.finish() }
                var updates = changes.makeAsyncIterator()
                _ = await updates.next()
            }
            #expect(h.engine.opened.isEmpty, "Open must wait for pending cache control before reaching the engine")
            await enableGate.resume()
            try await firstOpen.value
            #expect(h.c.remoteCacheRoute != nil, "Open must observe configureRemoteCache(enabled: true) from the control chain")
            #expect(RemoteCacheRouting.isCacheAddress(try #require(h.engine.opened.last).url))
            await h.closeAndRelease()

            // 2. Cache is on; configureRemoteCache(enabled: false) is queued behind a held control gate.
            // Open must wait and never even send a HEAD probe once the queued disable completes.
            let originBeforeDisable = h.origin.requests.count
            let disableGate = OpenGate()
            h.c.enqueueRemoteCacheControl { _ in await disableGate.pause() }
            await disableGate.waitUntilPaused()
            h.c.configureRemoteCache(enabled: false, capacity: 1 << 20)
            #expect(await h.c.remoteCache?.isEnabled == true)

            let secondOpen = Task { try await h.c.open(.init(source: .url(direct), autoplay: false)) }
            while h.c.model.phase != .opening(.startingPlayback) {
                let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                withObservationTracking { _ = h.c.model.phase } onChange: { change.yield(()); change.finish() }
                var updates = changes.makeAsyncIterator()
                _ = await updates.next()
            }
            #expect(h.engine.opened.count == 1)
            #expect(h.origin.requests.count == originBeforeDisable)
            await disableGate.resume()
            try await secondOpen.value
            #expect(h.engine.opened.last?.url == direct)
            #expect(h.c.remoteCacheRoute == nil)
            let requestsDuringDisabledOpen = Array(h.origin.requests.dropFirst(originBeforeDisable))
            #expect(requestsDuringDisabledOpen.allSatisfy { $0.method != "HEAD" },
                    "Waiting on the control chain must skip the cache probe when the queued disable runs")
            await h.closeAndRelease()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingOrSupersedingAnOpenDuringCacheProbeNeverStartsTheDirectEngine() async throws {
        try await withHarness { h in
            let bytes = Self.payload()
            let direct = h.base.appendingPathComponent("files/probe-cancel.mp4")
            h.origin.put("/files/probe-cancel.mp4", bytes, etag: "\"cancel-probe-v1\"", contentType: "video/mp4")
            let probeGate = OpenGate()
            h.c.remoteCacheProbeTransport = RemoteCacheHTTPTransport { _ in
                await probeGate.pause()
                throw RemoteCacheFetchError.upstream
            }
            var startedAVFoundation = false
            h.c.willStartAVFoundation = { startedAVFoundation = true }

            let opening = Task {
                try await h.c.open(.init(source: .url(direct), autoplay: false, enginePreference: .avfoundation))
            }
            await probeGate.waitUntilPaused()
            h.c.cancelOpen()
            await probeGate.resume()
            do {
                try await opening.value
                Issue.record("Cancelled open must throw")
            } catch let error as FlayerError {
                #expect(error.category == .cancelled)
            } catch is CancellationError {}
            #expect(!startedAVFoundation, "Cancelled open must not enter startEngineDirectly after makeRemoteCacheRoute returns nil")
            #expect(h.engine.opened.isEmpty, "Cancelled open must never start the direct engine")
            #expect(h.c.remoteCacheRoute == nil)
        }
    }

    @Test func airPlayEdgeCasesRejectStaleHandoffKeepPauseAndLeaveMPVAlone() async throws {
        try await withHarness { h in
            let direct = h.base.appendingPathComponent("files/airplay-edge.mp4")
            h.origin.put("/files/airplay-edge.mp4", Self.payload(), etag: "\"ap-edge-v1\"", contentType: "video/mp4")

            // 1. Stale hand-off rejected when closed before the task runs.
            try await h.c.open(.init(source: .url(direct), autoplay: true, enginePreference: .avfoundation))
            let stale = try #require(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: true, isPlaying: true))
            h.c.close()
            await stale.value
            await h.c.waitForRemoteCacheReleases()
            #expect(h.engine.opened.count == 1)

            // 2. Paused reopen preserves pause and position, revokes old route, and ignores subsequent route flapping.
            h.c.route.reset()
            try await h.c.open(.init(source: .url(direct), autoplay: false, enginePreference: .avfoundation))
            let local = try #require(h.c.remoteCacheRoute?.source.url)
            h.c.model.position = 9.25
            let paused = try #require(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: true, isPlaying: false))
            await paused.value
            await h.c.waitForRemoteCacheReleases()
            #expect(h.engine.opened.count == 3)
            #expect(h.engine.opened.last?.url == direct)
            #expect(h.engine.opened.last?.startPosition == 9.25)
            #expect(h.c.lastOpenRequest?.autoplay == false)
            #expect(try await Self.read(local, range: "bytes=0-15").status == 404)
            #expect(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: false, isPlaying: false) == nil)
            #expect(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: true, isPlaying: false) == nil)
            #expect(h.engine.opened.count == 3)
            await h.closeAndRelease()

            // 3. mpv item is never reopened by AVFoundation route updates.
            h.c.route.reset()
            let mkv = h.base.appendingPathComponent("files/airplay-mpv.mkv")
            h.origin.put("/files/airplay-mpv.mkv", Self.payload(0x77), etag: "\"m-v1\"")
            try await h.c.open(.init(source: .url(mkv), autoplay: true, enginePreference: .mpv))
            #expect(h.c.remoteCacheRoute != nil)
            #expect(h.c.applyAVFoundationRoute(videoCodec: "h264", externalPlaybackActive: true, isPlaying: true) == nil)
            #expect(h.engine.opened.count == 4)
            #expect(h.c.remoteCacheRoute != nil)
            await h.closeAndRelease()
        }
    }

    // MARK: Harness

    nonisolated static let driveFile = URL(string: "https://drive.example.invalid/library/film.mkv")!
    nonisolated static let otherDriveFile = URL(string: "https://drive.example.invalid/library/other.mkv")!
    nonisolated static let page = URL(string: "https://video.example.invalid/watch/cache-fixture")!

    @MainActor
    final class Harness {
        let folder: URL
        let root: URL
        let c: PlaybackCoordinator
        let origin: CacheOrigin
        let base: URL
        let engine = ScriptedEngine()

        init(folder: URL, persistHistory: Bool, origin: CacheOrigin, base: URL) {
            self.folder = folder
            root = folder.appendingPathComponent("RemoteBytes", isDirectory: true)
            self.origin = origin
            self.base = base
            var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                          persistHistory: persistHistory, playbackRangeStorageURL: nil)
            config.displayCapabilityOverride = .sdr
            config.similarFiles = .selected
            c = PlaybackCoordinator(configuration: config,
                playlist: PlaylistStore(fileURL: folder.appendingPathComponent("01 playlist.json"), preferences: nil, persistHistory: false),
                library: MediaLibrary(databaseURL: folder.appendingPathComponent("02 library.sqlite")),
                installsCommandRuntime: false)
            c.transcriptCache = FlayerTranscriptCache(
                directory: folder.appendingPathComponent("03 transcripts", isDirectory: true),
                translationDirectory: folder.appendingPathComponent("04 translations", isDirectory: true),
                writesLegacyCache: { false }
            )
            c.remoteCache = makeCache()
            let engine = self.engine
            c.scriptedEngineOpen = { _, media in try await engine.open(media) }
        }

        func makeCache(now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_900_000_000) }) -> RemoteMediaCache {
            RemoteMediaCache(root: root, capacity: 1 << 20, blockSize: Int64(RemoteCacheWiringTests.blockSize), minimumFreeSpace: 1024,
                             now: now, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        }

        func closeAndRelease() async {
            c.close()
            await c.waitForRemoteCacheReleases()
        }

        func cacheFiles() throws -> [URL] {
            guard FileManager.default.fileExists(atPath: root.path),
                  let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
            return try files.compactMap { candidate -> URL? in
                guard let url = candidate as? URL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
                return url
            }
        }
    }

    private func withHarness(persistHistory: Bool = true, _ body: (Harness) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCacheWiring-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        let harness = Harness(folder: folder, persistHistory: persistHistory, origin: origin, base: base)
        do { try await body(harness) }
        catch { await harness.c.shutdown(); throw error }
        await harness.c.shutdown()
    }

    nonisolated static func picture() -> CGImage? {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return context?.makeImage()
    }

    struct Response: Sendable {
        let status: Int
        let body: Data
    }

    private nonisolated static let clientQueue = DispatchQueue(label: "Flayer.Tests.CacheWiringClient")

    final class RawClientGate: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<Void, Error>?
        private var waiter: CheckedContinuation<Void, Error>?

        func resolve(_ result: Result<Void, Error>) {
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                guard outcome == nil else { return nil }
                outcome = result
                defer { waiter = nil }
                return waiter
            }
            pending?.resume(with: result)
        }

        var succeeded: Bool {
            lock.withLock {
                if case .success = outcome { return true }
                return false
            }
        }

        func wait(on connection: NWConnection) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let immediate: Result<Void, Error>? = lock.withLock {
                        if let outcome { return outcome }
                        waiter = continuation
                        return nil
                    }
                    if let immediate { continuation.resume(with: immediate) }
                }
            } onCancel: {
                connection.cancel()
            }
        }
    }

    struct LoopbackClientConnectError: Error, CustomStringConvertible {
        let state: String
        let localPort: UInt16
        let remoteHost: String
        let remotePort: UInt16
        let underlying: NWError
        let triedPorts: [UInt16]

        var description: String {
            if Self.isAddressInUse(underlying), triedPorts.count > 1 {
                return "Loopback NWConnection to \(remoteHost):\(remotePort) exhausted \(triedPorts.count) local ports on EADDRINUSE; ports tried: \(triedPorts); last state: .\(state)(\(underlying))"
            }
            return "Loopback NWConnection from 127.0.0.1:\(localPort) to \(remoteHost):\(remotePort) entered .\(state)(\(underlying)) (ports tried: \(triedPorts))"
        }

        static func isAddressInUse(_ error: NWError) -> Bool {
            if case .posix(let code) = error, code == .EADDRINUSE { return true }
            return false
        }
    }

    struct LoopbackListenerBindError: Error, CustomStringConvertible {
        let triedPorts: [UInt16]

        var description: String {
            "Loopback NWListener failed to bind after \(triedPorts.count) post-probe attempts; ports tried: \(triedPorts)"
        }
    }

    private nonisolated static let maxLoopbackBindAttempts = 32

    private nonisolated static let clientPortLock = NSLock()
    private nonisolated(unsafe) static var nextClientPort: UInt16 = {
        let base: UInt16 = 20_000
        let span: UInt16 = 29_000
        var rng = SystemRandomNumberGenerator()
        return base + UInt16.random(in: 0..<span, using: &rng)
    }()

    /// Connects a raw loopback `NWConnection` bound to a free local port in `20000..<49000` —
    /// disjoint from both test loopback listeners (`12000..<19000`) and macOS's ephemeral port range
    /// (`49152...65535`) used by product `.any` `NWListener`s.
    /// If another concurrent test process grabs the probed port before `NWConnection` finishes binding
    /// (`POSIXErrorCode.EADDRINUSE`, error `48`, before `.ready` and before any byte is sent), that
    /// unready socket is cancelled and port selection advances up to `maxLoopbackBindAttempts` (`32`)
    /// ports; every other `.waiting`/`.failed` error (or exhausting the 32-port bound) fails promptly
    /// with `LoopbackClientConnectError` naming the ports tried.
    nonisolated static func connectLoopbackClient(
        host: String = "127.0.0.1",
        port: NWEndpoint.Port,
        on queue: DispatchQueue,
        onCancelled: (@Sendable () -> Void)? = nil
    ) async throws -> NWConnection {
        try Task.checkCancellation()
        let resolvedHost = host == "localhost" ? "127.0.0.1" : host
        let base: UInt16 = 20_000
        let upper: UInt16 = 49_000
        var triedPorts: [UInt16] = []

        for _ in 0..<maxLoopbackBindAttempts {
            try Task.checkCancellation()
            var chosenLocalPort: UInt16?
            for _ in 0..<Int(upper - base) {
                try Task.checkCancellation()
                let candidate: UInt16 = clientPortLock.withLock {
                    let current = nextClientPort
                    nextClientPort = current + 1 >= upper ? base : current + 1
                    return current
                }
                if isLoopbackPortFree(candidate) {
                    chosenLocalPort = candidate
                    break
                }
            }
            guard let localRaw = chosenLocalPort, let localPort = NWEndpoint.Port(rawValue: localRaw) else {
                throw URLError(.cannotConnectToHost)
            }
            triedPorts.append(localRaw)
            let attemptsSnapshot = triedPorts

            let parameters = NWParameters.tcp
            if resolvedHost == "127.0.0.1" {
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: localPort)
            }
            let connection = NWConnection(host: .init(resolvedHost), port: port, using: parameters)
            let gate = RawClientGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.resolve(.success(()))
                case .waiting(let error):
                    gate.resolve(.failure(LoopbackClientConnectError(
                        state: "waiting", localPort: localRaw, remoteHost: resolvedHost,
                        remotePort: port.rawValue, underlying: error, triedPorts: attemptsSnapshot
                    )))
                    connection.cancel()
                case .failed(let error):
                    gate.resolve(.failure(LoopbackClientConnectError(
                        state: "failed", localPort: localRaw, remoteHost: resolvedHost,
                        remotePort: port.rawValue, underlying: error, triedPorts: attemptsSnapshot
                    )))
                    connection.cancel()
                case .cancelled:
                    gate.resolve(.failure(CancellationError()))
                    if gate.succeeded { onCancelled?() }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            do {
                try await gate.wait(on: connection)
                return connection
            } catch let connectError as LoopbackClientConnectError
                where LoopbackClientConnectError.isAddressInUse(connectError.underlying) {
                connection.cancel()
                try Task.checkCancellation()
                if triedPorts.count >= maxLoopbackBindAttempts {
                    throw connectError
                }
            } catch {
                connection.cancel()
                throw error
            }
        }
        throw URLError(.cannotConnectToHost)
    }

    nonisolated static func sendBytes(_ data: Data, on connection: NWConnection) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    nonisolated static func receiveChunk(on connection: NWConnection) async throws -> (Data?, Bool) {
        let result = try await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<(Data?, Bool), Never>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { bytes, _, complete, error in
                    continuation.resume(returning: (bytes, complete || error != nil))
                }
            }
        } onCancel: {
            connection.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    private nonisolated static let listenerPortLock = NSLock()
    private nonisolated(unsafe) static var nextListenerPort: UInt16 = {
        let base: UInt16 = 12_000
        let span: UInt16 = 7_000
        // Optional deterministic seed for runners with an explicit loopback-port allowlist.
        // Normal tests retain randomized allocation. Occupied candidates are still skipped.
        if let value = ProcessInfo.processInfo.environment["FLAYER_TEST_LOOPBACK_PORT_SEED"],
           let seed = UInt16(value), (base..<(base + span)).contains(seed) {
            return seed
        }
        var rng = SystemRandomNumberGenerator()
        return base + UInt16.random(in: 0..<span, using: &rng)
    }()

    /// Binds a loopback `NWListener` in `12000..<19000`, strictly disjoint from both `connectLoopbackClient`
    /// (`20000..<49000`) and macOS's ephemeral range (`49152...65535`). Uses a per-process random start
    /// offset and retries up to `maxLoopbackBindAttempts` (`32`) post-probe bind races across concurrent
    /// test processes before failing with the list of ports tried.
    nonisolated static func startNonEphemeralListener(
        on queue: DispatchQueue,
        newConnectionHandler: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> (NWListener, UInt16) {
        let base: UInt16 = 12_000
        let upper: UInt16 = 19_000
        var triedPorts: [UInt16] = []
        for _ in 0..<maxLoopbackBindAttempts {
            try Task.checkCancellation()
            var chosenPort: UInt16?
            for _ in 0..<Int(upper - base) {
                try Task.checkCancellation()
                let candidate: UInt16 = listenerPortLock.withLock {
                    let chosen = nextListenerPort
                    nextListenerPort = chosen + 1 >= upper ? base : chosen + 1
                    return chosen
                }
                if isLoopbackPortFree(candidate) {
                    chosenPort = candidate
                    break
                }
            }
            guard let candidate = chosenPort, let port = NWEndpoint.Port(rawValue: candidate) else {
                throw URLError(.cannotConnectToHost)
            }
            triedPorts.append(candidate)
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            guard let listener = try? NWListener(using: parameters) else { continue }
            let (outcomes, continuation) = AsyncStream.makeStream(of: Bool.self)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    continuation.yield(true)
                    continuation.finish()
                case .failed, .waiting, .cancelled:
                    continuation.yield(false)
                    continuation.finish()
                default:
                    break
                }
            }
            listener.newConnectionHandler = newConnectionHandler
            listener.start(queue: queue)
            let ready = await withTaskCancellationHandler {
                var result = false
                for await ok in outcomes { result = ok; break }
                return result
            } onCancel: {
                listener.cancel()
                continuation.finish()
            }
            try Task.checkCancellation()
            if ready { return (listener, candidate) }
            listener.cancel()
        }
        throw LoopbackListenerBindError(triedPorts: triedPorts)
    }

    private nonisolated static func isLoopbackPortFree(_ port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }

    /// A raw HTTP/1.1 client: records short bodies (a cache-only response that ends at a hole) without retries.
    nonisolated static func read(_ url: URL, range: String?) async throws -> Response {
        guard let port = url.port.flatMap({ UInt16(exactly: $0) }).flatMap({ NWEndpoint.Port(rawValue: $0) }),
              let host = url.host else { throw URLError(.badURL) }
        let connection = try await connectLoopbackClient(host: host, port: port, on: clientQueue)
        defer { connection.cancel() }
        var head = "GET \(url.path) HTTP/1.1\r\nHost: \(host):\(port.rawValue)\r\nConnection: close\r\n"
        if let range { head += "Range: \(range)\r\n" }
        try await sendBytes(Data((head + "\r\n").utf8), on: connection)
        var wire = Data()
        while true {
            let (data, finished) = try await receiveChunk(on: connection)
            if let data { wire.append(data) }
            if finished { break }
        }
        guard let boundary = wire.range(of: Data("\r\n\r\n".utf8)) else { throw URLError(.badServerResponse) }
        let line = String(decoding: wire.prefix(upTo: boundary.lowerBound), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let status = line.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        return Response(status: status, body: wire.subdata(in: boundary.upperBound..<wire.endIndex))
    }

    /// Returns `http://[::ffff:127.0.0.1]:<closedPort><path>`: outside `WebDAVClient.applyProxy`'s
    /// `ExceptionsList` (`localhost`, `127.0.0.1`, `::1`), requires no DNS lookup, and fails locally with TCP RST.
    nonisolated static func localRefusingNonExceptionHTTPURL(path: String) throws -> URL {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        try #require(named == 0)
        let port = UInt16(bigEndian: addr.sin_port)
        return try #require(URL(string: "http://[::ffff:127.0.0.1]:\(port)\(path)"))
    }
}

/// Plays like a player would: reads the address it is given (the whole file, or one range).
@MainActor
final class ScriptedEngine {
    var opened: [MediaSource] = []
    var bodies: [Data] = []
    var audioBodies: [Data] = []
    var reads = true
    var readRange: String?
    var failsThroughCache = false
    var onOpen: (@MainActor (MediaSource) async throws -> Void)?

    func open(_ media: MediaSource) async throws {
        opened.append(media)
        if let onOpen { try await onOpen(media) }
        if failsThroughCache, RemoteCacheRouting.isCacheAddress(media.url) {
            throw FlayerError(category: .network, message: "Scripted failure through the cache")
        }
        guard reads else { return }
        let response = try await RemoteCacheWiringTests.read(media.url, range: readRange)
        guard response.status == 200 || response.status == 206 else {
            throw FlayerError(category: .network, message: "Scripted read failed")
        }
        bodies.append(response.body)
        if let audioURL = media.audioURL {
            let audioResponse = try await RemoteCacheWiringTests.read(audioURL, range: readRange)
            guard audioResponse.status == 200 || audioResponse.status == 206 else {
                throw FlayerError(category: .network, message: "Scripted audio read failed")
            }
            audioBodies.append(audioResponse.body)
        }
    }
}

/// Deterministic gate for pausing an in-flight open during cancellation/supersede tests (no sleep).
actor OpenGate {
    private var paused = false
    private var released = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        paused = true
        for waiter in pauseWaiters { waiter.resume() }
        pauseWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { resumeWaiters.append($0) }
    }

    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }

    func resume() {
        released = true
        for waiter in resumeWaiters { waiter.resume() }
        resumeWaiters.removeAll()
    }
}

/// A drive whose files resolve to the scripted origin with an Authorization header. A refreshed
/// address, when given, is what every resolution after the first returns.
final class CacheDrive: RemoteDriveResolving, @unchecked Sendable {
    private let lock = NSLock()
    let stable: URL
    let target: URL
    let refreshed: URL?
    let other: (stable: URL, target: URL)?
    let includesAuthorization: Bool
    private var current: RemoteDriveVersion
    private var count = 0

    init(stable: URL, target: URL, version: RemoteDriveVersion, refreshed: URL? = nil, other: (URL, URL)? = nil,
         includesAuthorization: Bool = true) {
        self.stable = stable; self.target = target; self.refreshed = refreshed; current = version
        self.other = other.map { (stable: $0.0, target: $0.1) }
        self.includesAuthorization = includesAuthorization
    }

    var resolutions: Int { lock.withLock { count } }
    func setVersion(_ version: RemoteDriveVersion) { lock.withLock { current = version } }

    func owns(_ url: URL) -> Bool { url == stable || url == other?.stable }
    func driveID(of url: URL) -> String? { owns(url) ? "fixture-drive" : nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource {
        var result = source
        if source.url == other?.stable, let other { result.url = other.target }
        else {
            let n = lock.withLock { count += 1; return count }
            result.url = n > 1 ? (refreshed ?? target) : target
        }
        result.headers = includesAuthorization ? ["Authorization": "Basic fixture"] : [:]
        return result
    }
    func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        let version = lock.withLock { current }
        // The other file is a different file version of the same length.
        if source.url == other?.stable { return .init(size: version.size, etag: "\"other-v1\"") }
        return version
    }
}

/// A web page whose progressive rendition is at the scripted origin; each stream request returns the next address.
actor CachePageAdapter: LiveSiteAdapter {
    nonisolated let platform = FlayerLivePlatformInfo(id: "cache-fixture", displayName: "Fixture", brandColorHex: 0)
    let page: URL
    let renditions: [URL]
    let audioURL: URL?
    let audioRenditions: [URL]
    let headers: [String: String]
    let extraCandidates: [LiveStreamCandidate]
    private(set) var streamRequests = 0

    init(page: URL, renditions: [URL], audioURL: URL? = nil, audioRenditions: [URL] = [], headers: [String: String] = [:],
         extraCandidates: [LiveStreamCandidate] = []) {
        self.page = page; self.renditions = renditions; self.audioURL = audioURL
        self.audioRenditions = audioRenditions
        self.headers = headers; self.extraCandidates = extraCandidates
    }

    nonisolated func match(_ url: URL) -> FlayerLivePlatformMatch? {
        url == page ? .init(platform: platform, roomID: "1", normalizedURL: url) : nil
    }

    func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        .init(platform: platform, roomID: "1", pageURL: page, title: "Fixture", status: .replay)
    }

    func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        let index = streamRequests
        let url = renditions[min(index, renditions.count - 1)]
        let resolvedAudio = audioRenditions.isEmpty ? audioURL : audioRenditions[min(index, audioRenditions.count - 1)]
        streamRequests += 1
        let primary = LiveStreamCandidate(id: "fixture.720", variantID: "fixture.720", label: "720p", url: url,
                                          headers: headers, audioURL: resolvedAudio, transport: .http, container: "mp4",
                                          lineID: "fixture", height: 720)
        return [primary] + extraCandidates
    }
}

/// The scripted origin: byte ranges, HEAD, an optional ETag, optional missing lengths and refusals; every request is recorded.
final class CacheOrigin: @unchecked Sendable {
    typealias Request = LoopbackHTTPServer.Request
    struct File {
        var bytes: Data
        var etag: String?
        var sendsLength: Bool
        var forbidden: Bool
        var headAllowed: Bool
        var contentEncoding: String?
        var contentType: String
    }

    private var listener: NWListener?
    private var stopped = false
    private let queue = DispatchQueue(label: "Flayer.Tests.CacheOrigin")
    private let lock = NSLock()
    private var files: [String: File] = [:]
    private var recorded: [Request] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var holdFrom: Int?
    private var held: [(NWConnection, Data)] = []

    /// Ranged GETs that start at or after offset wait until releaseHeldRanges().
    func holdRanges(from offset: Int) { lock.withLock { holdFrom = offset } }

    func releaseHeldRanges() {
        let pending = lock.withLock { () -> [(NWConnection, Data)] in
            holdFrom = nil
            defer { held.removeAll() }
            return held
        }
        for (connection, reply) in pending { send(reply, on: connection) }
    }

    private func send(_ reply: Data, on connection: NWConnection) {
        connection.send(content: reply, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                connection.cancel()
            }
        })
    }

    init() throws {}

    deinit { stop() }

    var requests: [Request] { lock.withLock { recorded } }
    var gets: Int { requests.filter { $0.method == "GET" }.count }

    func put(_ path: String, _ bytes: Data, etag: String? = nil, sendsLength: Bool = true, forbidden: Bool = false, headAllowed: Bool = false,
             contentEncoding: String? = nil, contentType: String = "video/x-matroska") {
        lock.withLock {
            files[path] = File(bytes: bytes, etag: etag, sendsLength: sendsLength, forbidden: forbidden, headAllowed: headAllowed,
                               contentEncoding: contentEncoding, contentType: contentType)
        }
    }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let key = ObjectIdentifier(connection)
            let isStopped = self.lock.withLock { () -> Bool in
                if self.stopped { return true }
                self.connections[key] = connection
                return false
            }
            if isStopped { connection.cancel(); return }
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
                else if case .failed = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
            }
            connection.start(queue: self.queue)
            self.receive(connection, pending: Data())
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if shouldCancel {
            created.cancel()
            throw URLError(.cancelled)
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener
            listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    func proxiedReply(for request: Request) -> Data {
        lock.withLock { Self.reply(request, file: files[request.path]) }
    }

    private func receive(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
            guard let self, error == nil else { connection.cancel(); return }
            let data = pending + (chunk ?? Data())
            if let request = LoopbackHTTPServer.parse(data) {
                let reply = self.lock.withLock { () -> Data? in
                    self.recorded.append(request)
                    let reply = Self.reply(request, file: self.files[request.path])
                    let start = request.header("range").flatMap { $0.dropFirst(6).split(separator: "-").first.flatMap { Int($0) } }
                    if let holdFrom = self.holdFrom, request.method == "GET", let start, start >= holdFrom {
                        self.held.append((connection, reply))
                        return nil
                    }
                    return reply
                }
                if let reply { self.send(reply, on: connection) }
            } else if !end, data.count < 16 * 1024 {
                self.receive(connection, pending: data)
            } else {
                connection.cancel()
            }
        }
    }

    private static func reply(_ request: Request, file: File?) -> Data {
        guard let file else { return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8) }
        if file.forbidden, !(file.headAllowed && request.method == "HEAD") {
            return Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        let bytes = file.bytes
        let range = file.sendsLength ? request.header("range").flatMap { LoopbackHTTPServer.byteRange($0, length: bytes.count) } : nil
        let span = range ?? 0..<bytes.count
        var head: String
        if range != nil, span.isEmpty {
            head = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(bytes.count)\r\nContent-Length: 0\r\n"
        } else if range != nil {
            head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(bytes.count)\r\n"
            head += "Content-Length: \(span.count)\r\n"
        } else {
            head = "HTTP/1.1 200 OK\r\n"
            if file.sendsLength { head += "Content-Length: \(span.count)\r\n" }
        }
        head += "Connection: close\r\nContent-Type: \(file.contentType)\r\n"
        if file.sendsLength { head += "Accept-Ranges: bytes\r\n" }
        if let contentEncoding = file.contentEncoding { head += "Content-Encoding: \(contentEncoding)\r\n" }
        if let etag = file.etag { head += "ETag: \(etag)\r\n" }
        var wire = Data((head + "\r\n").utf8)
        if request.method != "HEAD", !(range != nil && span.isEmpty) { wire.append(bytes.subdata(in: span)) }
        return wire
    }
}

/// Loopback HTTP proxy stub: records every proxied HTTP/CONNECT request and serves HTTP targets from CacheOrigin.
final class LoopbackHTTPProxy: @unchecked Sendable {
    typealias Request = LoopbackHTTPServer.Request
    private let origin: CacheOrigin
    private var listener: NWListener?
    private var stopped = false
    private let queue = DispatchQueue(label: "Flayer.Tests.LoopbackHTTPProxy")
    private let lock = NSLock()
    private var recorded: [Request] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(origin: CacheOrigin) throws {
        self.origin = origin
    }

    deinit { stop() }

    var requests: [Request] { lock.withLock { recorded } }
    var gets: Int { requests.filter { $0.method == "GET" }.count }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let key = ObjectIdentifier(connection)
            let isStopped = self.lock.withLock { () -> Bool in
                if self.stopped { return true }
                self.connections[key] = connection
                return false
            }
            if isStopped { connection.cancel(); return }
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
                else if case .failed = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
            }
            connection.start(queue: self.queue)
            self.receive(connection, pending: Data())
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if shouldCancel {
            created.cancel()
            throw URLError(.cancelled)
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener
            listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    private func receive(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
            guard let self, error == nil else { connection.cancel(); return }
            let data = pending + (chunk ?? Data())
            if let request = LoopbackHTTPServer.parse(data) {
                self.lock.withLock { self.recorded.append(request) }
                let reply: Data
                if request.method == "CONNECT" {
                    reply = Data("HTTP/1.1 502 Tunnel Unsupported In Stub\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                } else {
                    reply = self.origin.proxiedReply(for: request)
                }
                connection.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                        connection.cancel()
                    }
                })
            } else if !end, data.count < 16 * 1024 {
                self.receive(connection, pending: data)
            } else {
                connection.cancel()
            }
        }
    }
}

/// Records the exact `URLSessionConfiguration` produced by `RemoteCacheHTTPTransport.sessionConfiguration`
/// for each upstream request and serves fixture bytes in memory (supporting both http and https matrix rows).
actor ProxyDecisionRecorder {
    struct Decision: Sendable {
        let url: URL
        let method: String
        let hasNoProxyDictionary: Bool
        let isEmptyDictionary: Bool
        let httpProxyHost: String?
        let httpProxyPort: Int?
        let httpsProxyHost: String?
        let httpsProxyPort: Int?
    }

    private let videoBytes: Data
    private let audioBytes: Data
    private let expiredGetURLs: Set<URL>
    private var recorded: [Decision] = []

    init(videoBytes: Data, audioBytes: Data, expiredGetURLs: Set<URL> = []) {
        self.videoBytes = videoBytes
        self.audioBytes = audioBytes
        self.expiredGetURLs = expiredGetURLs
    }

    func decisions() -> [Decision] { recorded }

    nonisolated func transport() -> RemoteCacheHTTPTransport {
        RemoteCacheHTTPTransport(sendWithProxy: { request, proxy in
            try await self.handle(request, proxy: proxy)
        })
    }

    private func handle(_ request: URLRequest, proxy: RemoteCacheUpstream.Proxy) throws -> RemoteCacheHTTPExchange {
        let target = try #require(request.url)
        let config = RemoteCacheHTTPTransport.sessionConfiguration(for: request, proxy: proxy.resolvedURL)
        let dictionary = config.connectionProxyDictionary
        recorded.append(Decision(
            url: target,
            method: request.httpMethod ?? "GET",
            hasNoProxyDictionary: dictionary == nil,
            isEmptyDictionary: dictionary?.isEmpty == true,
            httpProxyHost: dictionary?["HTTPProxy"] as? String,
            httpProxyPort: dictionary?["HTTPPort"] as? Int,
            httpsProxyHost: dictionary?["HTTPSProxy"] as? String,
            httpsProxyPort: dictionary?["HTTPSPort"] as? Int
        ))

        if request.httpMethod != "HEAD", expiredGetURLs.contains(target) {
            let forbidden = try #require(HTTPURLResponse(
                url: target, statusCode: 403, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "0"]))
            return RemoteCacheHTTPExchange(response: forbidden, next: { nil }, cancel: {})
        }

        let payload = target.path.hasSuffix(".m4a") ? audioBytes : videoBytes
        let mime = target.path.hasSuffix(".m4a") ? "audio/mp4" : "video/mp4"
        let range = request.value(forHTTPHeaderField: "Range").flatMap { LoopbackHTTPServer.byteRange($0, length: payload.count) }
        let span = range ?? 0..<payload.count
        let status = range == nil ? 200 : (span.isEmpty ? 416 : 206)
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "ETag": "\"matrix-v1\"",
            "Content-Length": String(range != nil && span.isEmpty ? 0 : span.count),
        ]
        if range != nil {
            headers["Content-Range"] = span.isEmpty ? "bytes */\(payload.count)" : "bytes \(span.lowerBound)-\(span.upperBound - 1)/\(payload.count)"
        }
        let response = try #require(HTTPURLResponse(url: target, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
        let slice = request.httpMethod == "HEAD" || (range != nil && span.isEmpty) ? Data() : payload.subdata(in: span)
        let queue = SliceQueue(slice)
        return RemoteCacheHTTPExchange(response: response, next: { await queue.next() }, cancel: {})
    }

    private actor SliceQueue {
        private var data: Data?
        init(_ data: Data) { self.data = data.isEmpty ? nil : data }
        func next() -> Data? { defer { data = nil }; return data }
    }
}

/// Settings persistence, identities, and the two other readers of a cached file (audio extraction and AVFoundation).
@Suite("Remote byte cache integration", .serialized, .timeLimit(.minutes(1)))
struct RemoteCacheIntegrationTests {
    @Test func preferencesWrittenBeforeTheCacheExistedDecodeWithItsDefaults() throws {
        let old = Data(#"{"version": 1, "persistHistory": false, "resumePlayback": true, "httpProxy": "", "webDAVServers": []}"#.utf8)
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: old)
        #expect(decoded.remoteCacheEnabled)
        #expect(decoded.remoteCacheCapacity == 8 * 1024 * 1024 * 1024)
        #expect(decoded.persistHistory == false)
        var changed = decoded
        changed.remoteCacheEnabled = false
        changed.remoteCacheCapacity = 2 * 1024 * 1024 * 1024
        let again = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(changed))
        #expect(again == changed)
        let damaged = Data(#"{"remoteCacheEnabled": "yes", "remoteCacheCapacity": -5}"#.utf8)
        let tolerant = try JSONDecoder().decode(FlayerPreferences.self, from: damaged)
        #expect(tolerant.remoteCacheEnabled)
        #expect(tolerant.remoteCacheCapacity == 0)
    }

    @Test func identitiesNeedALengthAndAVersionAndIgnoreSignatures() throws {
        let stable = try #require(URL(string: "https://dav.example.invalid/library/film.mkv"))
        #expect(RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable, version: nil) == nil)
        #expect(RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable, version: .init(size: nil, etag: "\"a\"")) == nil)
        #expect(RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable, version: .init(size: 10)) == nil)
        #expect(RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable, version: .init(size: 10, etag: "W/\"weak\"")) == nil)
        let tagged = try #require(RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable, version: .init(size: 10, etag: "\"a\"")))
        let dated = try #require(RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable,
                                                                  version: .init(size: 10, modified: Date(timeIntervalSince1970: 5))))
        #expect(tagged != dated)
        #expect(tagged != RemoteCacheRouting.driveIdentity(driveID: "d", stable: stable, version: .init(size: 11, etag: "\"a\"")))
        // A declared version is never compared with the headers of a CDN the drive redirects to.
        #expect(tagged.validator?.matches(etag: "\"cdn\"", lastModified: nil) == nil)

        let page = try #require(URL(string: "https://video.example.invalid/watch?v=1"))
        #expect(RemoteCacheRouting.webIdentity(page: page, formatID: "f", totalLength: nil) == nil)
        let web = try #require(RemoteCacheRouting.webIdentity(page: page, formatID: "f", totalLength: 99))
        #expect(web != RemoteCacheRouting.webIdentity(page: page, formatID: "g", totalLength: 99))
        #expect(web != RemoteCacheRouting.webIdentity(page: page, formatID: "f", totalLength: 98))

        let signedA = try #require(URL(string: "https://cdn.example.invalid/v.mp4?id=7&expires=1&signature=abc"))
        let signedB = try #require(URL(string: "https://user:secret@cdn.example.invalid/v.mp4?id=7&expires=2&signature=def"))
        let probe = RemoteCacheProbeResult(totalLength: 50, etag: "\"x\"")
        #expect(RemoteCacheRouting.directIdentity(signedA, probe: probe) == RemoteCacheRouting.directIdentity(signedB, probe: probe))
        #expect(RemoteCacheRouting.directIdentity(signedA, probe: .init(totalLength: 50)) == nil)
        #expect(RemoteCacheRouting.directIdentity(signedA, probe: .init(etag: "\"x\"")) == nil)
        for manifest in ["https://cdn.example.invalid/a.m3u8", "https://cdn.example.invalid/a.mpd", "file:///Volumes/Media/Example.mkv"] {
            #expect(!RemoteCacheRouting.mayRoute(try #require(URL(string: manifest))))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func audioExtractionOfACachedFileReadsNothingFromTheNetwork() async throws {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let wav = Self.stereoWAV()
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        origin.put("/files/talk.wav", wav, etag: "\"talk-v1\"", contentType: "audio/wav")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCacheExtract-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteMediaCache(root: folder.appendingPathComponent("RemoteBytes"), capacity: 1 << 22, minimumFreeSpace: 1024,
                                     freeSpace: { _ in 1 << 30 }, clock: { 0 })
        let source = MediaSource(url: base.appendingPathComponent("files/talk.wav"), kind: .url)
        let identity = RemoteCacheIdentity.directURL(source.url, totalLength: Int64(wav.count), validator: .etag("\"talk-v1\""))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: source.url), fileExtension: "wav")
        // The player read the file once.
        let player = try #require(await cache.localURL(for: descriptor))
        #expect(try await RemoteCacheWiringTests.read(player, range: nil).body == wav)
        await cache.release(player)
        let requests = origin.requests.count

        var background = descriptor
        background.options = .init(cacheOnly: false, priority: .background, persistent: true)
        let output = folder.appendingPathComponent("audio.wav")
        try await AudioExtractor(executableURL: ffmpeg).extract(from: source, to: output, duration: 1,
            cacheRoute: RemoteCacheRelayRoute(cache: cache, descriptor: background))
        let audio = try AVAudioFile(forReading: output)
        #expect(audio.fileFormat.channelCount == 1)
        #expect(audio.fileFormat.sampleRate == 16_000)
        #expect(origin.requests.count == requests, "The extraction must read the cached bytes, not the network")
    }

    /// App Transport Security: the test host has no ATS exception, and AVFoundation still reads the cache's
    /// plain-http loopback address. (The packaged app additionally declares NSAllowsLocalNetworking.)
    @Test(.timeLimit(.minutes(1)))
    func avFoundationReadsThroughTheLoopbackAddress() async throws {
        let wav = Self.stereoWAV()
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        origin.put("/files/tone.wav", wav, etag: "\"tone-v1\"", contentType: "audio/wav")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCacheAV-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteMediaCache(root: folder, capacity: 1 << 22, minimumFreeSpace: 1024, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        let url = base.appendingPathComponent("files/tone.wav")
        let descriptor = RemoteCacheDescriptor(identity: .directURL(url, totalLength: Int64(wav.count), validator: .etag("\"tone-v1\"")),
                                               upstream: .init(url: url), contentType: "audio/wav", fileExtension: "wav")
        let local = try #require(await cache.localURL(for: descriptor))
        #expect(local.scheme == "http" && local.host == "127.0.0.1")
        let asset = AVURLAsset(url: local)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 1) < 0.01)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 1)
        #expect(!origin.requests.isEmpty)
        await cache.release(local)
    }

    /// Real libmpv (R3): opens a drive WAV through the coordinator's byte cache, populates the disk cache,
    /// and a fresh cache instance over the same folder lets libmpv reopen it with zero upstream requests.
    @MainActor
    @Test(.timeLimit(.minutes(1)), .enabled(if: MPVBackend.defaultLibraryCandidates.contains {
        FileManager.default.fileExists(atPath: $0)
    }))
    func realMPVPlaysAndReopensACachedDriveFileWithoutUpstreamRequests() async throws {
        let wav = Self.stereoWAV()
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        origin.put("/drive/tone.wav", wav, contentType: "audio/wav")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCacheMPV-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("RemoteBytes", isDirectory: true)
        func makeCache() -> RemoteMediaCache {
            RemoteMediaCache(root: root, capacity: 1 << 22, blockSize: 16 * 1024, minimumFreeSpace: 1024,
                             now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        }
        var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        config.displayCapabilityOverride = .sdr
        config.similarFiles = .selected
        let c = PlaybackCoordinator(configuration: config,
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: false),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")),
            installsCommandRuntime: false)
        defer { c.library.close() }
        let stable = URL(string: "https://drive.example.invalid/library/tone.wav")!
        c.drives = CacheDrive(stable: stable, target: base.appendingPathComponent("drive/tone.wav"),
                              version: .init(size: Int64(wav.count), etag: "\"mpv-v1\""))
        c.remoteCache = makeCache()

        do {
            try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
            let route = try #require(c.remoteCacheRoute)
            #expect(RemoteCacheRouting.isCacheAddress(route.source.url))
            #expect(c.model.capabilities.supportsThumbnails)
            // Ensure the entire file is cached (mpv may buffer all 32 KiB on open; complete any remaining blocks via loopback).
            _ = try await RemoteCacheWiringTests.read(route.source.url, range: nil)
            #expect(await c.remoteCache?.fractionCached(for: route.identity) == 1)
            c.close()
            await c.waitForRemoteCacheReleases()

            let requestsBefore = origin.requests.count
            #expect(requestsBefore > 0)
            c.remoteCache = makeCache()
            try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
            let secondRoute = try #require(c.remoteCacheRoute)
            #expect(RemoteCacheRouting.isCacheAddress(secondRoute.source.url))
            #expect(c.item.stage == .ready)
            #expect(origin.requests.count == requestsBefore, "Real libmpv reopen on a new cache must make zero upstream requests")
        } catch {
            await c.shutdown()
            throw error
        }
        await c.shutdown()
    }

    /// The thumbnail service and its ffmpeg fallback can seek through a cached loopback MKV without upstream requests.
    @Test(.timeLimit(.minutes(1)))
    func ffmpegHoverThumbnailReadsCachedLoopbackWithoutNetwork() async throws {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCacheThumbFFmpeg-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let mkv = folder.appendingPathComponent("sample.mkv")
        let encoded = try await BackendProcess.run(executable: ffmpeg,
            arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y",
                        "-f", "lavfi", "-i", "testsrc2=size=64x64:rate=5:duration=3",
                        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", mkv.path],
            timeout: 20, killProcessGroup: true)
        try #require(encoded.status == 0)
        let bytes = try Data(contentsOf: mkv)
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        origin.put("/files/sample.mkv", bytes, etag: "\"mkv-v1\"", contentType: "video/x-matroska")
        origin.put("/files/it's.mkv", bytes, etag: "\"mkv-quote-v1\"", contentType: "video/x-matroska")
        let cache = RemoteMediaCache(root: folder.appendingPathComponent("RemoteBytes"), capacity: 1 << 22, minimumFreeSpace: 1024,
                                     freeSpace: { _ in 1 << 30 }, clock: { 0 })
        let url = base.appendingPathComponent("files/sample.mkv")
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(bytes.count), validator: .etag("\"mkv-v1\""))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: url),
                                               contentType: "video/x-matroska", fileExtension: "mkv")
        // Populate cache completely.
        let playerURL = try #require(await cache.localURL(for: descriptor))
        #expect(try await RemoteCacheWiringTests.read(playerURL, range: nil).body == bytes)
        await cache.release(playerURL)
        let requestsBefore = origin.requests.count

        // Now decode a hover frame through a cache-only registration using the real PlaybackThumbnailService.
        var cacheOnly = descriptor
        cacheOnly.options = .init(cacheOnly: true, priority: .background, persistent: true)
        let thumbURL = try #require(await cache.localURL(for: cacheOnly))
        let service = PlaybackThumbnailService()
        let image = await service.thumbnail(cachedRemote: thumbURL, identity: identity.key, seconds: 0, maxPixelWidth: 64, generation: 1)
        let startFrame = await PlaybackThumbnailService.ffmpegImage(url: mkv, time: 0, width: 64)
        let localFrame = await PlaybackThumbnailService.ffmpegImage(url: mkv, time: 2, width: 64)
        let cachedFrame = await PlaybackThumbnailService.ffmpegImage(url: thumbURL, time: 2, width: 64)
        await cache.release(thumbURL)
        let quotedURL = try #require(URL(string: base.absoluteString + "/files/it's.mkv"))
        let quotedFrame = await PlaybackThumbnailService.ffmpegImage(url: quotedURL, time: 2, width: 64)
        #expect(image != nil, "Real thumbnail decoder (AVFoundation / ffmpeg) must decode a cached loopback MKV")
        #expect(origin.requests.filter { $0.path == "/files/sample.mkv" }.count == requestsBefore,
                "Cache-only hover decode must never hit upstream")
        let startPixels = try #require(startFrame?.dataProvider?.data) as Data
        let expectedPixels = try #require(localFrame?.dataProvider?.data) as Data
        let cachedPixels = try #require(cachedFrame?.dataProvider?.data) as Data
        let quotedPixels = try #require(quotedFrame?.dataProvider?.data) as Data
        #expect(startPixels != expectedPixels)
        #expect(cachedPixels == expectedPixels)
        #expect(quotedPixels == expectedPixels, "Real ffmpeg must open a loopback URL containing a single quote")
    }

    static func stereoWAV() -> Data {
        let audioBytes: UInt32 = 8_000 * 2 * 2
        var bytes = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
        }
        append(audioBytes + 36)
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(2)); append(UInt32(8_000)); append(UInt32(32_000))
        append(UInt16(4)); append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(audioBytes)
        bytes.append(Data((0..<Int(audioBytes)).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
        return bytes
    }
}
