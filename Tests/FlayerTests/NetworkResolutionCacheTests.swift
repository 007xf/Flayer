import Foundation
import Testing
@testable import Flayer

@MainActor
struct NetworkResolutionCacheTests {
    private let page = URL(string: "https://videos.example.invalid/watch/1")!
    private let video = URL(string: "https://media.example.invalid/film.mp4")!
    private let options = LiveRankingOptions(decoders: .init(hardware: []))
    private let instant = Date(timeIntervalSince1970: 1_900_000_000)

    @Test func webResultRoundTripsAcrossInstancesAndHonorsCanonicalPageAndRanking() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tracked = URL(string: page.absoluteString + "?utm_source=example")!
        let cache = WebResolutionCache(directory: folder, now: { instant })
        let renditions = [candidate(id: "best", height: 1080), candidate(id: "smaller", height: 720)]
        cache.store(resolution(renditions), page: tracked, options: options, allowDisk: true)
        #expect(cache.lookup(page: page, options: options, allowDisk: false)?.selected.id == "best")

        let reopened = WebResolutionCache(directory: folder, now: { instant })
        #expect(reopened.lookup(page: page, options: options, allowDisk: false) == nil)
        var changed = options
        changed.preferredAudioLanguages = ["ja"]
        #expect(reopened.lookup(page: page, options: changed, allowDisk: true) == nil)
        let hit = try #require(reopened.lookup(page: page, options: options, allowDisk: true))
        #expect(hit.room.title == "Example video")
        #expect(hit.candidates.map(\.id) == ["best", "smaller"])
        #expect(hit.candidates.map(\.height) == [1080, 720])
        #expect(hit.selected.url == video)
        #expect(hit.selected.headers == ["Accept": "*/*"])

        reopened.remove(page: tracked, options: options)
        #expect(reopened.lookup(page: page, options: options, allowDisk: true) == nil)
        #expect(WebResolutionCache(directory: folder, now: { instant }).lookup(page: page, options: options, allowDisk: true) == nil)
    }

    @Test func webValidityUsesEarliestAddressOrResolverLeaseAndBoundsUnknownLeases() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var now = instant
        let cache = WebResolutionCache(directory: folder, now: { now })
        let audioExpiry = Int(instant.timeIntervalSince1970) + 90
        var primary = candidate()
        primary.expiresAt = instant.addingTimeInterval(600)
        primary.audioURL = URL(string: "https://media.example.invalid/audio.m4a?expires=\(audioExpiry)")!
        primary.backupURLs = [URL(string: "https://backup.example.invalid/film.mp4?expires=\(audioExpiry - 10)")!]
        cache.store(resolution([primary]), page: page, options: options, allowDisk: true)
        now = instant.addingTimeInterval(49)
        #expect(cache.lookup(page: page, options: options, allowDisk: true) != nil)
        now = instant.addingTimeInterval(50)
        #expect(cache.lookup(page: page, options: options, allowDisk: true) == nil)

        now = instant
        cache.store(resolution([candidate()]), page: page, options: options, allowDisk: true)
        now = instant.addingTimeInterval(299)
        #expect(WebResolutionCache(directory: folder, now: { now }).lookup(page: page, options: options, allowDisk: true) != nil)
        now = instant.addingTimeInterval(300)
        #expect(WebResolutionCache(directory: folder, now: { now }).lookup(page: page, options: options, allowDisk: true) == nil)

        now = instant
        var leased = candidate()
        leased.expiresAt = instant.addingTimeInterval(1_000)
        cache.store(resolution([leased]), page: page, options: options, allowDisk: true)
        now = instant.addingTimeInterval(969)
        #expect(WebResolutionCache(directory: folder, now: { now }).lookup(page: page, options: options, allowDisk: true) != nil)
        now = instant.addingTimeInterval(970)
        #expect(WebResolutionCache(directory: folder, now: { now }).lookup(page: page, options: options, allowDisk: true) == nil)
    }

    @Test func webDoesNotPersistPrivateAnswersOrPartiallyDropRenditions() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = WebResolutionCache(directory: folder, now: { instant })
        let freshCache = WebResolutionCache(directory: folder, now: { instant })
        let privateFixture = UUID().uuidString
        let clean = candidate()
        let otherPage = URL(string: "https://videos.example.invalid/watch/2")!
        var privateAnswer = candidate(id: "second", height: 720)
        let deadline = Int(instant.timeIntervalSince1970) + 600
        privateAnswer.audioURL = URL(string: "https://media.example.invalid/audio.m4a?expires=\(deadline)&sig=\(privateFixture)")!

        cache.store(resolution([clean], pageURL: otherPage), page: otherPage, options: options, allowDisk: true)
        cache.store(resolution([clean, privateAnswer]), page: page, options: options, allowDisk: true)
        #expect(cache.lookup(page: page, options: options, allowDisk: true)?.candidates.count == 2)
        #expect(freshCache.lookup(page: page, options: options, allowDisk: true) == nil)

        privateAnswer.headers["Authorization"] = "Bearer " + privateFixture
        privateAnswer.headers["Cookie"] = "session=" + privateFixture
        cache.store(resolution([clean, privateAnswer]), page: page, options: options, allowDisk: true)
        #expect(cache.lookup(page: page, options: options, allowDisk: true) == nil)

        let privatePage = URL(string: page.absoluteString + "?token=" + privateFixture)!
        cache.store(resolution([clean]), page: privatePage, options: options, allowDisk: true)
        cache.store(resolution([clean], scope: .resolveAgain), page: page, options: options, allowDisk: true)
        #expect(cache.lookup(page: page, options: options, allowDisk: true) == nil)
        #expect(cache.lookup(page: privatePage, options: options, allowDisk: true) == nil)

        var pathSigned = clean
        pathSigned.url = URL(string: "https://media.example.invalid/token/\(privateFixture)/film.mp4")!
        cache.store(resolution([pathSigned]), page: page, options: options, allowDisk: true)
        #expect(freshCache.lookup(page: page, options: options, allowDisk: true) == nil)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let disk = try Data(contentsOf: #require(files.first))
        let text = String(decoding: disk, as: UTF8.self)
        let containsPrivateFixture = text.contains(privateFixture)
        #expect(!containsPrivateFixture)
        #expect(freshCache.lookup(page: otherPage, options: options, allowDisk: true) != nil)
    }

    @Test func webHistoryOffUsesMemoryAndClearDeletesBothTiers() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = WebResolutionCache(directory: folder, now: { instant })
        cache.store(resolution([candidate()]), page: page, options: options, allowDisk: false)
        #expect(cache.lookup(page: page, options: options, allowDisk: false) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        cache.store(resolution([candidate()]), page: page, options: options, allowDisk: true)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        cache.clear()
        #expect(cache.lookup(page: page, options: options, allowDisk: true) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func webLiveAndUnknownResultsNeverEnterTheCache() {
        let cache = WebResolutionCache(now: { instant })
        for status in [LiveRoomInfo.Status.live, .unknown] {
            cache.store(resolution([candidate()], status: status), page: page, options: options, allowDisk: true)
            #expect(cache.lookup(page: page, options: options, allowDisk: true) == nil)
        }
    }

    @Test func webLookupBypassesAnonymousResultWhenLoginIsAvailable() async {
        let store = LiveSessionStore()
        let resolver = NativeLiveResolver(session: .init(store: store), capabilities: .init())
        let bilibili = URL(string: "https://www.bilibili.com/video/BV1ab411c7mD")!
        #expect(await resolver.mayReuseWebResolution(for: bilibili, options: options))
        let values: [HTTPCookiePropertyKey: Any] = [
            .domain: ".bilibili.com", .path: "/", .name: "SESSDATA", .value: UUID().uuidString
        ]
        guard let fixture = HTTPCookie(properties: values) else { Issue.record("Invalid cookie fixture"); return }
        await store.importCookies([fixture], platformID: "bilibili")
        #expect(await !resolver.mayReuseWebResolution(for: bilibili, options: options))
        await store.clear(platformID: "bilibili")
        #expect(await resolver.mayReuseWebResolution(for: bilibili, options: options))

        var browserOption = options
        browserOption.googleCookieBrowser = .safari
        let youtube = URL(string: "https://www.youtube.com/watch?v=12345678901")!
        #expect(await !resolver.mayReuseWebResolution(for: youtube, options: browserOption))
    }

    @Test func driveCacheExpiresAndRejectsResolutionFromOlderProviderRegistration() {
        var now = instant
        let cache = DriveResolutionCache(now: { now })
        let registry = RemoteDriveRegistry()
        let provider = TestDrive()
        registry.setProviders([provider], for: .webDAV)
        let source = MediaSource(url: provider.base.appendingPathComponent("movie.mp4"), kind: .url)
        let revision = registry.resolutionCacheRevision
        var resolved = source
        let deadline = Int(instant.timeIntervalSince1970) + 10
        resolved.url = URL(string: "https://cdn.example.invalid/film.mp4?expires=\(deadline)")!
        cache.store(resolved, source: source, resolver: registry, expectedRevision: revision)
        now = instant.addingTimeInterval(4)
        #expect(cache.lookup(source: source, resolver: registry)?.url == resolved.url)
        now = instant.addingTimeInterval(5)
        #expect(cache.lookup(source: source, resolver: registry) == nil)

        now = instant
        resolved.url = video
        cache.store(resolved, source: source, resolver: registry, expectedRevision: revision)
        now = instant.addingTimeInterval(29)
        #expect(cache.lookup(source: source, resolver: registry)?.url == video)
        now = instant.addingTimeInterval(30)
        #expect(cache.lookup(source: source, resolver: registry) == nil)

        cache.store(resolved, source: source, resolver: registry, expectedRevision: revision)
        registry.setProviders([provider], for: .webDAV)
        #expect(cache.lookup(source: source, resolver: registry) == nil)
        cache.store(resolved, source: source, resolver: registry, expectedRevision: revision)
        #expect(cache.lookup(source: source, resolver: registry) == nil)
        cache.store(resolved, source: source, resolver: registry)
        cache.remove(source: source, resolver: registry)
        #expect(cache.lookup(source: source, resolver: registry) == nil)
    }

    @Test func addressLeaseSupportsPresignedObjectAndPathForms() {
        let aws = URL(string: "https://media.example.invalid/film.mp4?X-Amz-Date=20300317T174640Z&X-Amz-Expires=90")!
        let google = URL(string: "https://media.example.invalid/film.mp4?X-Goog-Date=20300317T174640Z&X-Goog-Expires=90")!
        let path = URL(string: "https://media.example.invalid/hls/expire/1900000090/master.m3u8")!
        let akamai = URL(string: "https://media.example.invalid/master.m3u8?hdnts=st%3D1900000000~exp%3D1900000090")!
        let akamaiPath = URL(string: "https://media.example.invalid/exp=1900000090/film.mp4")!
        for url in [aws, google, path, akamai, akamaiPath] {
            #expect(ResolutionLease.expiry(url) == instant.addingTimeInterval(90))
        }
    }

    private func candidate(id: String = "best", height: Int = 1080) -> LiveStreamCandidate {
        .init(id: id, variantID: id, label: "\(height)p", url: video, headers: ["Accept": "*/*"],
              transport: .http, container: "mp4", lineID: "primary", height: height)
    }

    private func resolution(_ items: [LiveStreamCandidate], status: LiveRoomInfo.Status = .replay,
                            scope: LiveRoomResolution.WebCacheScope = .publicPlayback, pageURL: URL? = nil) -> LiveRoomResolution {
        .init(room: .init(platform: .init(id: "generic", displayName: "Example", brandColorHex: 0), roomID: "1", pageURL: pageURL ?? page,
                         title: "Example video", status: status), candidates: items, selected: items[0], warnings: [], resolvedAt: instant,
              timing: .init(roomSeconds: 0, streamSeconds: 0, probeSeconds: 0), webCacheScope: scope)
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-resolution-cache-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

private struct TestDrive: RemoteDriveProvider {
    let id = "test-drive"
    let displayName = "Test drive"
    let base = URL(string: "https://drive.example.invalid/folder/")!
    var rootFolder: RemoteDriveFolder { .init(url: base) }
    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url, kind: .url) }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { entry.url }
    func ownership(of url: URL) -> Int? { url.absoluteString.hasPrefix(base.absoluteString) ? 1 : nil }
}
