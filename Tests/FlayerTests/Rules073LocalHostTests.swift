import Foundation
import os
import Testing
@testable import Flayer

private final class Rules073LocalHostProtocol: URLProtocol {
    struct StubResponse: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
        let redirectTo: URL?
    }

    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> StubResponse?)?>(initialState: nil)
    private static let seenLock = OSAllocatedUnfairLock<[URL]>(initialState: [])

    static func install(_ handler: @escaping @Sendable (URLRequest) -> StubResponse?) {
        seenLock.withLock { $0 = [] }
        handlerLock.withLock { $0 = handler }
    }

    static func clear() {
        handlerLock.withLock { $0 = nil }
        seenLock.withLock { $0 = [] }
    }

    static var requestedURLs: [URL] {
        seenLock.withLock { $0 }
    }

    static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: timeout)
        config.protocolClasses = [Self.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.seenLock.withLock { $0.append(url) }
        guard let stub = Self.handlerLock.withLock({ $0?(request) }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if let redirectTo = stub.redirectTo {
            let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: ["Location": redirectTo.absoluteString])!
            var next = URLRequest(url: redirectTo)
            next.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Rules 073 D2: configured local host names", .serialized)
struct Rules073LocalHostTests {
    private static let nonPublicTargets: [String] = [
        "http://192.168.1.50/seg.ts",
        "http://10.0.0.5/seg.ts",
        "http://127.0.0.1:8080/seg.ts",
        "http://[::1]:8080/seg.ts",
        "http://169.254.169.254/latest",
        "http://[fe80::1]/seg.ts",
        "http://192.0.2.1/seg.ts",
    ]

    @Test(arguments: ["nas.local", "NAS.LOCAL", "nas.local.", "media.nas.local", "media.nas.local.", "nas", "NAS", "local", "my-nas"])
    func localConfiguredSourceNamesAllowLocalTargetsOnlyWhenMarkedConfigured(_ host: String) throws {
        let source = try #require(URL(string: "http://\(host)/api.php/provide/vod/"))
        for targetRaw in Self.nonPublicTargets {
            let target = try #require(URL(string: targetRaw))
            #expect(VodProbe.isAllowedFetchURL(target, initialURL: source, initialIsConfiguredSource: true),
                    "configured local host \(host) must allow \(targetRaw)")
            #expect(!VodProbe.isAllowedFetchURL(target, initialURL: source),
                    "strict default without initialIsConfiguredSource must refuse \(host) -> \(targetRaw)")
        }
    }

    @Test(arguments: [
        "catalog.example.com",
        "nas.home.arpa",
        "ai.",
        "local.",
        "nas.",
        "x.local.example.com",
        ".local",
        ".local.",
        "a.evil-local",
        "evil-local.",
        "foo.localx",
        "nas..local",
        "nas.local..",
        "8.8.8.8",
        "[2001:4860:4860::8888]",
        "0x08080808",
        "0X08080808",
        "134744072",
        "01002004010",
        "99999999999999999999",
    ])
    func nonLocalAndPublicNumericHostsStayPublicEvenWhenConfigured(_ host: String) throws {
        let source = try #require(URL(string: "http://\(host)/api.php/provide/vod/"))
        for targetRaw in Self.nonPublicTargets {
            let target = try #require(URL(string: targetRaw))
            #expect(!VodProbe.isAllowedFetchURL(target, initialURL: source, initialIsConfiguredSource: true),
                    "host \(host) must not authorize \(targetRaw)")
            #expect(!VodProbe.isAllowedFetchURL(target, initialURL: source),
                    "strict default must refuse \(host) -> \(targetRaw)")
        }
    }

    @Test(arguments: ["0x7f000001", "2130706433", "1", "0x100000000", "0x10000000000000000"])
    func singleLabelNumericLocalAndNonUnicastKeepExistingResult(_ host: String) throws {
        let source = try #require(URL(string: "http://\(host)/api.php/provide/vod/"))
        let target = try #require(URL(string: "http://192.168.1.50/seg.ts"))
        let baseline = VodProbe.isAllowedFetchURL(target, initialURL: source)
        let configured = VodProbe.isAllowedFetchURL(target, initialURL: source, initialIsConfiguredSource: true)
        #expect(baseline == configured)
        #expect(configured == true)
    }

    @Test func httpsDowngradeAmbiguousTargetsAndPreviousHopsKeepExistingRules() throws {
        let httpsLocal = try #require(URL(string: "https://nas.local/api.php/provide/vod/"))
        let httpsSingle = try #require(URL(string: "https://nas/api.php/provide/vod/"))
        let httpTarget = try #require(URL(string: "http://192.168.1.50/seg.ts"))
        let httpsTarget = try #require(URL(string: "https://192.168.1.50/seg.ts"))
        #expect(!VodProbe.isAllowedFetchURL(httpTarget, initialURL: httpsLocal, initialIsConfiguredSource: true))
        #expect(!VodProbe.isAllowedFetchURL(httpTarget, initialURL: httpsSingle, initialIsConfiguredSource: true))
        #expect(VodProbe.isAllowedFetchURL(httpsTarget, initialURL: httpsLocal, initialIsConfiguredSource: true))
        #expect(VodProbe.isAllowedFetchURL(httpsTarget, initialURL: httpsSingle, initialIsConfiguredSource: true))

        // Ambiguous numeric targets stay refused even from a local configured source.
        let httpLocal = try #require(URL(string: "http://nas.local/api.php/provide/vod/"))
        for badTarget in ["http://127.0.0.999/a", "http://999.999.999.999/a", "http://1.2.3.4.5/a"] {
            let url = try #require(URL(string: badTarget))
            #expect(!VodProbe.isAllowedFetchURL(url, initialURL: httpLocal, initialIsConfiguredSource: true))
        }

        // Target hostnames stay global; a public source cannot hop through nas.local to a private literal.
        let publicSource = try #require(URL(string: "http://catalog.example.com/api.php/provide/vod/"))
        let nasLocalTarget = try #require(URL(string: "http://nas.local/master.m3u8"))
        let nasTarget = try #require(URL(string: "http://nas/master.m3u8"))
        #expect(VodProbe.isAllowedFetchURL(nasLocalTarget, initialURL: publicSource, initialIsConfiguredSource: true))
        #expect(VodProbe.isAllowedFetchURL(nasTarget, initialURL: publicSource, initialIsConfiguredSource: true))
        #expect(!VodProbe.isAllowedFetchURL(httpTarget, initialURL: publicSource, previousURL: nasLocalTarget, initialIsConfiguredSource: true))
        #expect(!VodProbe.isAllowedFetchURL(httpTarget, initialURL: publicSource, previousURL: nasTarget, initialIsConfiguredSource: true))
    }

    @Test func cinemaDefaultAndParserStayStrictAndCinemaSourceNeverSetsConfiguredFlag() throws {
        // Strict default for cinema poster URLs on nas / nas.local redirecting to private/loopback/link-local.
        for initialRaw in ["http://nas/a.jpg", "http://nas.local/a.jpg"] {
            let initial = try #require(URL(string: initialRaw))
            for redirectRaw in ["http://192.168.1.5/b.jpg", "http://127.0.0.1/b.jpg", "http://[::1]/b.jpg", "http://169.254.169.254/b.jpg"] {
                let redirect = try #require(URL(string: redirectRaw))
                #expect(!VodProbe.isAllowedFetchURL(redirect, initialURL: initial, previousURL: initial),
                        "default policy must refuse \(initialRaw) -> \(redirectRaw)")
            }
        }

        // VodHLSParser.parse uses the playlist's own address as configuredOrigin and must NOT gain the name rule.
        for playlistBaseRaw in ["http://nas.local/hls/master.m3u8", "http://nas/hls/master.m3u8"] {
            let base = try #require(URL(string: playlistBaseRaw))
            let privateMedia = """
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXTINF:4.0,
            http://192.168.1.50/seg0.ts
            """
            #expect(VodHLSParser.parse(privateMedia, baseURL: base) == .invalid)

            let privateMaster = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720
            http://127.0.0.1/720p.m3u8
            """
            #expect(VodHLSParser.parse(privateMaster, baseURL: base) == .invalid)
        }

        // Source guard: no file under Sources/Flayer/Cinema sets initialIsConfiguredSource.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let cinemaDir = repoRoot.appendingPathComponent("Sources/Flayer/Cinema", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: cinemaDir, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            #expect(!text.contains("initialIsConfiguredSource"), "\(fileURL.lastPathComponent) must not set initialIsConfiguredSource")
        }
        #expect(scanned > 0)
    }

    @Test func probeAllowsLocalConfiguredSourceLineRedirectAndKeyAndRefusesPublicSources() async throws {
        defer { Rules073LocalHostProtocol.clear() }
        let segmentBytes = Data(repeating: 0x00, count: 4096)
        let encryptedBytes = Data(repeating: 0xE3, count: 1024)
        Rules073LocalHostProtocol.install { request in
            guard let url = request.url else { return nil }
            switch (url.host, url.path) {
            case ("192.168.1.50", "/master.m3u8"):
                let body = """
                #EXTM3U
                #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080
                http://127.0.0.1:9001/redir.m3u8
                """
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(body.utf8), redirectTo: nil)
            case ("127.0.0.1", "/redir.m3u8"):
                return .init(status: 302, headers: [:], body: Data(), redirectTo: URL(string: "http://10.0.0.5/media.m3u8"))
            case ("10.0.0.5", "/media.m3u8"):
                let body = """
                #EXTM3U
                #EXT-X-TARGETDURATION:4
                #EXTINF:4.0,
                http://192.168.1.50/seg0.ts
                """
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(body.utf8), redirectTo: nil)
            case ("192.168.1.50", "/seg0.ts"):
                return .init(status: 200, headers: ["Content-Type": "video/mp2t"], body: segmentBytes, redirectTo: nil)
            case ("192.168.1.50", "/enc.m3u8"):
                let body = """
                #EXTM3U
                #EXT-X-TARGETDURATION:4
                #EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1/k.key"
                #EXTINF:4.0,
                http://192.168.1.50/enc.seg
                """
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(body.utf8), redirectTo: nil)
            case ("192.168.1.50", "/enc.seg"):
                return .init(status: 200, headers: ["Content-Type": "application/octet-stream"], body: encryptedBytes, redirectTo: nil)
            case ("cdn.example.com", "/redir-to-private.mp4"):
                return .init(status: 302, headers: [:], body: Data(), redirectTo: URL(string: "http://127.0.0.1/secret.mp4"))
            case ("cdn.example.com", "/enc-private-key.m3u8"):
                let body = """
                #EXTM3U
                #EXT-X-TARGETDURATION:4
                #EXT-X-KEY:METHOD=AES-128,URI="http://192.168.1.50/k.key"
                #EXTINF:4.0,
                http://cdn.example.com/enc.seg
                """
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(body.utf8), redirectTo: nil)
            case ("cdn.example.com", "/enc.seg"):
                return .init(status: 200, headers: ["Content-Type": "application/octet-stream"], body: encryptedBytes, redirectTo: nil)
            default:
                return .init(status: 404, headers: [:], body: Data(), redirectTo: nil)
            }
        }

        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 4096, configuration: Rules073LocalHostProtocol.configuration)

        // 1. Both `.local` and bare single-label configured sources probe private HLS + private redirect + private AES-128 key URI.
        for sourceRaw in ["http://nas.local/api.php/provide/vod/", "http://nas/api.php/provide/vod/"] {
            let source = VodSource(name: "示例源 A", baseURL: try #require(URL(string: sourceRaw))) // l10n-ignore
            let clearLine = VodPlayLine(index: 0, name: "hd", episodes: [
                VodEpisode(number: 1, label: "1", streamURL: try #require(URL(string: "http://192.168.1.50/master.m3u8"))),
            ])
            let encLine = VodPlayLine(index: 1, name: "enc", episodes: [
                VodEpisode(number: 1, label: "1", streamURL: try #require(URL(string: "http://192.168.1.50/enc.m3u8"))),
            ])
            let title = VodTitle(
                id: "m:时轨之门|\(sourceRaw)",
                titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2024), // l10n-ignore
                title: "时轨之门", // l10n-ignore
                year: 2024,
                offers: [VodOffer(source: source, vodID: "1", title: "时轨之门", year: 2024, lines: [clearLine, encLine], detailLoaded: true)] // l10n-ignore
            )
            let results = await probe.probe(title: title, forceRefresh: true)
            let clearResult = try #require(results.first { $0.selection.lineName == "hd" })
            #expect(clearResult.playable && clearResult.resolutionHeight == 1080)
            let encResult = try #require(results.first { $0.selection.lineName == "enc" })
            #expect(encResult.requiresPlaybackVerification && !encResult.playable)
        }

        // 2. Public source (`catalog.example.com`) and non-.local multi-label (`nas.home.arpa`) refuse private line, redirect and key URI.
        for publicRaw in ["http://catalog.example.com/api.php/provide/vod/", "http://nas.home.arpa/api.php/provide/vod/"] {
            Rules073LocalHostProtocol.install { request in
                guard let url = request.url else { return nil }
                if url.host == "cdn.example.com", url.path == "/redir-to-private.mp4" {
                    return .init(status: 302, headers: [:], body: Data(), redirectTo: URL(string: "http://127.0.0.1/secret.mp4"))
                }
                if url.host == "cdn.example.com", url.path == "/enc-private-key.m3u8" {
                    let body = """
                    #EXTM3U
                    #EXT-X-TARGETDURATION:4
                    #EXT-X-KEY:METHOD=AES-128,URI="http://192.168.1.50/k.key"
                    #EXTINF:4.0,
                    http://cdn.example.com/enc.seg
                    """
                    return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(body.utf8), redirectTo: nil)
                }
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: segmentBytes, redirectTo: nil)
            }
            let source = VodSource(name: "示例源 B", baseURL: try #require(URL(string: publicRaw))) // l10n-ignore
            let lines = [
                VodPlayLine(index: 0, name: "direct-private", episodes: [
                    VodEpisode(number: 1, label: "1", streamURL: try #require(URL(string: "http://192.168.1.50/master.m3u8"))),
                ]),
                VodPlayLine(index: 1, name: "redir-private", episodes: [
                    VodEpisode(number: 1, label: "1", streamURL: try #require(URL(string: "http://cdn.example.com/redir-to-private.mp4"))),
                ]),
                VodPlayLine(index: 2, name: "key-private", episodes: [
                    VodEpisode(number: 1, label: "1", streamURL: try #require(URL(string: "http://cdn.example.com/enc-private-key.m3u8"))),
                ]),
            ]
            let title = VodTitle(
                id: "m:星环战记|\(publicRaw)",
                titleKey: VodIdentity.titleKey(title: "星环战记", year: 2024), // l10n-ignore
                title: "星环战记", // l10n-ignore
                year: 2024,
                offers: [VodOffer(source: source, vodID: "2", title: "星环战记", year: 2024, lines: lines, detailLoaded: true)] // l10n-ignore
            )
            let results = await probe.probe(title: title, forceRefresh: true)
            #expect(results.count == 3)
            #expect(results.allSatisfy { !$0.canAttemptPlayback && $0.failure == .unreachable })
            let requested = Rules073LocalHostProtocol.requestedURLs
            #expect(!requested.contains { $0.host == "192.168.1.50" || $0.host == "127.0.0.1" })
        }
    }

    @Test func catalogPostersAndDriveProviderResolveHonorLocalNamesAndRefusePublicSources() async throws {
        defer { Rules073LocalHostProtocol.clear() }
        let privatePoster = try #require(URL(string: "http://192.168.1.50/poster.jpg"))
        let privateStream = try #require(URL(string: "http://192.168.1.50/ep1.m3u8"))

        // 1. VodOffer.init (VodCatalog.swift:53)
        for localRaw in ["http://nas.local/api.php/provide/vod/", "http://nas/api.php/provide/vod/"] {
            let source = VodSource(name: "示例源 A", baseURL: try #require(URL(string: localRaw))) // l10n-ignore
            let item = VodCMSItem(vodID: "10", name: "晴空物语", posterURL: privatePoster, year: 2024) // l10n-ignore
            #expect(VodOffer(source: source, item: item).posterURL == privatePoster)
        }
        for publicRaw in ["http://catalog.example.com/api.php/provide/vod/", "http://nas.home.arpa/api.php/provide/vod/"] {
            let source = VodSource(name: "示例源 B", baseURL: try #require(URL(string: publicRaw))) // l10n-ignore
            let item = VodCMSItem(vodID: "10", name: "晴空物语", posterURL: privatePoster, year: 2024) // l10n-ignore
            #expect(VodOffer(source: source, item: item).posterURL == nil)
        }

        // 2. VodCatalog.loadDetail (VodCatalog.swift:472) & VodDriveProvider.resolve (VodDriveProvider.swift:82)
        Rules073LocalHostProtocol.install { _ in
            let payload: [String: Any] = [
                "code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20,
                "list": [[
                    "vod_id": "10",
                    "vod_name": "雾港的回声", // l10n-ignore
                    "vod_year": "2024",
                    "vod_pic": privatePoster.absoluteString,
                    "vod_play_from": "hd",
                    "vod_play_url": "第01集$\(privateStream.absoluteString)", // l10n-ignore
                ]],
            ]
            let data = try! JSONSerialization.data(withJSONObject: payload)
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: data, redirectTo: nil)
        }
        let client = VodCMSClient(timeout: 5, configuration: Rules073LocalHostProtocol.configuration)
        let catalog = VodCatalog(client: client)

        let dir = try ArtworkTestSupport.scratchFolder("rules073-d2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let itemStore = VodItemStore(databaseURL: dir.appendingPathComponent("items.sqlite"))
        defer { itemStore.close() }

        for (raw, shouldAllow) in [
            ("http://nas.local/api.php/provide/vod/", true),
            ("http://nas/api.php/provide/vod/", true),
            ("http://catalog.example.com/api.php/provide/vod/", false),
            ("http://nas.home.arpa/api.php/provide/vod/", false),
        ] {
            let source = VodSource(name: "示例源", baseURL: try #require(URL(string: raw)), enabled: true) // l10n-ignore
            let unloaded = VodOffer(source: source, vodID: "10", title: "雾港的回声", posterURL: nil, year: 2024, lines: [], detailLoaded: false) // l10n-ignore
            let title = VodTitle(id: "m:\(raw)", titleKey: "k-\(raw)", title: "雾港的回声", year: 2024, offers: [unloaded]) // l10n-ignore
            let (loaded, failures) = await catalog.loadDetail(for: title)
            #expect(failures.isEmpty)
            #expect(loaded.posterURL == (shouldAllow ? privatePoster : nil), "loadDetail poster for \(raw)")
            #expect(loaded.offers.first?.posterURL == (shouldAllow ? privatePoster : nil), "offer poster for \(raw)")

            let stable = try #require(VodIdentity.stableSource(title: "雾港的回声", titleKey: "k\(source.id.uuidString.prefix(8))", year: 2024, episodeNumber: 1, isFilm: false)) // l10n-ignore
            let record = VodItemRecord(
                path: stable.url.absoluteString, titleKey: "k\(source.id.uuidString.prefix(8))",
                title: "雾港的回声", year: 2024, sourceID: source.id, vodID: "10", line: "hd", episode: 1, episodeLabel: "第01集" // l10n-ignore
            )
            try itemStore.save(record, persistHistory: false)
            let provider = VodDriveProvider(itemStore: itemStore, sources: { [source] }, client: client)
            if shouldAllow {
                let resolved = try await provider.resolve(stable)
                #expect(resolved.url == privateStream)
            } else {
                await #expect(throws: FlayerError.self) {
                    _ = try await provider.resolve(stable)
                }
            }
        }
    }

    @MainActor @Test func r2SingleLabelSourceAddSaveLoadProbeAndImportRefusal() async throws {
        defer { Rules073LocalHostProtocol.clear() }
        let dir = try ArtworkTestSupport.scratchFolder("rules073-r2-d2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefsURL = dir.appendingPathComponent("prefs.json")
        let prefs = FlayerPreferencesStore(fileURL: prefsURL, mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.vodEnabled = true
        prefs.value.vodSupply.options.importEnabled = true
        prefs.value.vodSupply.options.subscriptionsEnabled = true

        let privatePoster = try #require(URL(string: "http://192.168.0.10/poster.jpg"))
        let privateStream = try #require(URL(string: "http://192.168.0.10/ep1.m3u8"))
        let segmentData = Data(repeating: 0x00, count: 65_536)
        Rules073LocalHostProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.host == "nas" && url.path.contains("/api.php/provide/vod") {
                let payload: [String: Any] = [
                    "code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20,
                    "list": [[
                        "vod_id": "77",
                        "vod_name": "时轨之门", // l10n-ignore
                        "vod_year": "2024",
                        "vod_pic": privatePoster.absoluteString,
                        "vod_play_from": "hd",
                        "vod_play_url": "第01集$\(privateStream.absoluteString)", // l10n-ignore
                    ]],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: data, redirectTo: nil)
            }
            if url.absoluteString == privateStream.absoluteString {
                let media = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nhttp://192.168.0.10/seg0.ts\n"
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(media.utf8), redirectTo: nil)
            }
            if url.absoluteString == "http://192.168.0.10/seg0.ts" {
                return .init(status: 200, headers: ["Content-Type": "video/mp2t"], body: segmentData, redirectTo: nil)
            }
            return .init(status: 404, headers: [:], body: Data(), redirectTo: nil)
        }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let client = VodCMSClient(timeout: 5, configuration: Rules073LocalHostProtocol.configuration)
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LocalHostProtocol.configuration)
        let store = VodStore(preferences: { prefs }, library: library, client: client, probe: probe, automaticSourceMaintenance: false)
        defer { store.itemStore.close() }

        // 1. Add single-label source with explicit scheme through VodStore.addSource.
        let added = try store.addSource(address: "http://nas:8080/api.php/provide/vod/", name: "NAS", testImmediately: false)
        #expect(added.baseURL.absoluteString == "http://nas:8080")
        #expect(added.apiEndpointURL.absoluteString == "http://nas:8080/api.php/provide/vod/")
        #expect(try VodSource.validatedBaseURL("http://nas").absoluteString == "http://nas")
        #expect(try VodSource.validatedBaseURL("https://nas:8080/api.php/provide/vod/").absoluteString == "https://nas:8080")

        // 2. Encode/decode round trip (both VodSource and FlayerPreferences) and VodSource.sanitized keep it.
        let decodedSource = try JSONDecoder().decode(VodSource.self, from: JSONEncoder().encode(added))
        #expect(decodedSource == added)
        #expect(VodSource.sanitized([decodedSource]) == [added])
        let reopenedPrefs = FlayerPreferencesStore(fileURL: prefsURL, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(reopenedPrefs.value.vodSources.map(\.baseURL) == [added.baseURL])

        // 3. Full catalogue, poster, probe, and playback resolution through this validated/reloaded source.
        let catalog = VodCatalog(client: client)
        let unloaded = VodOffer(source: decodedSource, vodID: "77", title: "时轨之门", posterURL: nil, year: 2024, lines: [], detailLoaded: false) // l10n-ignore
        let title = VodTitle(id: "m:nas:77", titleKey: "k-nas-77", title: "时轨之门", year: 2024, offers: [unloaded]) // l10n-ignore
        let (loaded, failures) = await catalog.loadDetail(for: title)
        #expect(failures.isEmpty)
        #expect(loaded.posterURL == privatePoster)
        #expect(loaded.offers.first?.lines.first?.episodes.first?.streamURL == privateStream)

        let probed = await probe.probe(title: loaded, forceRefresh: true)
        #expect(probed.count == 1 && probed[0].playable)

        let stable = try #require(VodIdentity.stableSource(title: "时轨之门", titleKey: "knas7700", year: 2024, episodeNumber: 1, isFilm: false)) // l10n-ignore
        let record = VodItemRecord(path: stable.url.absoluteString, titleKey: "knas7700", title: "时轨之门", year: 2024, // l10n-ignore
                                   sourceID: decodedSource.id, vodID: "77", line: "hd", episode: 1, episodeLabel: "第01集") // l10n-ignore
        try store.itemStore.save(record, persistHistory: false)
        let provider = VodDriveProvider(itemStore: store.itemStore, sources: { [decodedSource] }, client: client)
        let resolved = try await provider.resolve(stable)
        #expect(resolved.url == privateStream)

        // 4. Bare single labels without scheme, numeric single labels, and trailing-dot single labels stay refused.
        for refused in ["nas", "nas:8080", "movies", "http://1", "http://2130706433", "http://0x7f000001", "http://nas."] {
            #expect(throws: FlayerError.self, "expected refusal for \(refused)") {
                _ = try VodSource.validatedBaseURL(refused)
            }
            #expect(throws: FlayerError.self, "expected addSource refusal for \(refused)") {
                _ = try store.addSource(address: refused, testImmediately: false)
            }
        }

        // 5. directEndpoint default stays strict; TVBox import and subscriptions still refuse http://nas and http://nas.local.
        let nasParts = try #require(URLComponents(string: "http://nas/api.php/provide/vod/"))
        #expect(VodSource.directEndpoint(nasParts) == nil)

        let importPayload = try JSONSerialization.data(withJSONObject: [
            "sites": [
                ["type": 1, "name": "LocalBare", "api": "http://nas/api.php/provide/vod/"],
                ["type": 1, "name": "LocalPort", "api": "http://nas:8080/api.php/provide/vod/"],
                ["type": 1, "name": "LocalMDNS", "api": "http://nas.local/api.php/provide/vod/"],
            ],
        ])
        let importReport = try VodTVBoxImport.parse(importPayload)
        #expect(importReport.accepted.isEmpty)
        #expect(importReport.skipped.map(\.reason) == [.unsafeEndpoint, .unsafeEndpoint, .unsafeEndpoint])

        await #expect(throws: VodSupplyError.invalidAddress) {
            _ = try await store.subscribeSourceList("http://nas/list.json")
        }
        await #expect(throws: VodSupplyError.invalidAddress) {
            _ = try await store.subscribeSourceList("http://nas.local/list.json")
        }

        // Feed served over loopback containing http://nas and http://nas.local refuses both entries.
        let server = try LoopbackHTTPServer { _ in
            .json([
                "sites": [
                    ["type": 1, "name": "LocalBare", "api": "http://nas/api.php/provide/vod/"],
                    ["type": 1, "name": "LocalMDNS", "api": "http://nas.local/api.php/provide/vod/"],
                ],
            ])
        }
        let feedBase = try await server.start()
        defer { server.stop() }
        var feedClient = VodCMSClient(timeout: 5)
        feedClient.publicTransport = VodPublicMetadataTransport(loopbackFixture: feedBase)
        let feedStore = VodStore(preferences: { prefs }, library: library, client: feedClient, probe: probe, automaticSourceMaintenance: false)
        defer { feedStore.itemStore.close() }
        await #expect(throws: VodSupplyError.invalidConfig) {
            _ = try await feedStore.subscribeSourceList(feedBase.appendingPathComponent("feed.json").absoluteString)
        }
        #expect(!feedStore.sources.contains { $0.baseURL.host == "nas.local" })
    }

    @MainActor @Test func r3RestrictedSingleLabelSourceRefusedAndManualAtJSONSurvivesReload() throws {
        // 1. T7: Stored restricted record with http://nas must be refused by both decoder and VodSource.sanitized.
        let manual = try VodSource(name: "NAS", address: "http://nas")
        var rawPublicOnly = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(manual)) as? [String: Any])
        rawPublicOnly["publicNetworkOnly"] = true
        let publicOnlyData = try JSONSerialization.data(withJSONObject: rawPublicOnly)
        #expect(throws: FlayerError.self) {
            _ = try JSONDecoder().decode(VodSource.self, from: publicOnlyData)
        }

        var rawImportedOrigin = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(manual)) as? [String: Any])
        rawImportedOrigin["publicNetworkOnly"] = false
        rawImportedOrigin["origin"] = ["importedConfig": [String: Any]()]
        let importedOriginData = try JSONSerialization.data(withJSONObject: rawImportedOrigin)
        #expect(throws: FlayerError.self) {
            _ = try JSONDecoder().decode(VodSource.self, from: importedOriginData)
        }

        var inMemoryRestricted = VodSource(name: "NAS", baseURL: try #require(URL(string: "http://nas")))
        inMemoryRestricted.publicNetworkOnly = true
        #expect(VodSource.sanitized([inMemoryRestricted]).isEmpty)

        var inMemoryImported = VodSource(name: "NAS", baseURL: try #require(URL(string: "http://nas")))
        inMemoryImported.origin = .importedConfig
        #expect(VodSource.sanitized([inMemoryImported]).isEmpty)

        // 2. T7: Manual http://nas/api.php/provide/vod/at/json has non-nil importedEndpoint and survives encode/decode & prefs reload.
        let atJSON = try VodSource(name: "NAS JSON", address: "http://nas/api.php/provide/vod/at/json")
        #expect(atJSON.baseURL.absoluteString == "http://nas")
        #expect(atJSON.importedEndpoint?.absoluteString == "http://nas/api.php/provide/vod/at/json")
        #expect(atJSON.fixedAPIQuery == [URLQueryItem(name: "at", value: "json")])
        let decodedAtJSON = try JSONDecoder().decode(VodSource.self, from: JSONEncoder().encode(atJSON))
        #expect(decodedAtJSON == atJSON)
        #expect(decodedAtJSON.importedEndpoint == atJSON.importedEndpoint)

        let dir = try ArtworkTestSupport.scratchFolder("rules073-r3-t7")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefsURL = dir.appendingPathComponent("prefs.json")
        let prefs = FlayerPreferencesStore(fileURL: prefsURL, mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.vodEnabled = true
        prefs.value.vodSources = [atJSON]
        let reloaded = FlayerPreferencesStore(fileURL: prefsURL, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(reloaded.value.vodSources.count == 1)
        #expect(reloaded.value.vodSources[0] == atJSON)
        #expect(reloaded.value.vodSources[0].importedEndpoint?.absoluteString == "http://nas/api.php/provide/vod/at/json")
    }
}
