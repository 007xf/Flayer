import Foundation
import Testing
@testable import Flayer

private actor TitleDetailServiceTransport: ArtworkTransport {
    struct Call: Equatable, Sendable {
        let path: String
        let language: String?
    }

    private(set) var calls: [Call] = []
    var overview = "A quiet harbour."
    var fails = false
    private var shouldHold = false
    private var held: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []

    func configure(overview: String? = nil, fails: Bool = false, holdNext: Bool = false) {
        if let overview { self.overview = overview }
        self.fails = fails
        shouldHold = holdNext
    }

    func waitForHeldRequest() async {
        guard held == nil else { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func resume() {
        held?.resume()
        held = nil
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        let path = request.url.path
        let language = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "language" }?.value
        calls.append(Call(path: path, language: language))
        if shouldHold {
            shouldHold = false
            await withCheckedContinuation { continuation in
                held = continuation
                observers.forEach { $0.resume() }
                observers.removeAll()
            }
        }
        if fails { return .init(status: 500) }
        if request.isImage {
            return .init(status: 200, body: ArtworkTestSupport.jpeg(width: 320, height: 180))
        }
        let payload: [String: Any]
        switch path {
        case "/3/movie/71":
            payload = ["id": 71, "title": "Paper Harbour", "original_title": "Paper Harbour", "original_language": "en",
                       "overview": overview, "tagline": "A story by the sea", "backdrop_path": "/harbour.jpg"]
        case "/3/tv/71":
            payload = ["id": 71, "name": "Paper Harbour", "original_name": "Paper Harbour", "original_language": "en",
                       "overview": overview, "tagline": "A story by the sea", "seasons": [["season_number": 1, "name": "Season 1", "overview": overview]]]
        case "/3/movie/71/credits", "/3/tv/71/credits":
            payload = ["id": 71, "cast": [], "crew": []]
        case "/3/tv/71/season/1":
            payload = ["id": 710, "season_number": 1, "name": "Season 1", "overview": overview,
                       "episodes": [["episode_number": 1, "name": "Arrival", "overview": overview]]]
        default:
            return .init(status: 404)
        }
        return .init(status: 200, body: try JSONSerialization.data(withJSONObject: payload))
    }
}

@MainActor
@Suite("Title detail service")
struct FlayerTitleDetailServiceTests {
    @MainActor
    private final class Rig {
        let library: HomeLibraryRig
        let store: ArtworkStore
        let transport = TitleDetailServiceTransport()
        let clock = FakeArtworkClock()
        let title: HomeTitle
        let credentials = RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])
        var matching = true
        var history = true

        init() throws {
            let library = try HomeLibraryRig(label: "title-detail")
            self.library = library
            store = try #require(library.library.artworkStore)
            title = HomeFixtures.title("Paper Harbour (2021).mkv")
        }

        func service(isolated: Bool = false) -> FlayerTitleDetailService {
            let online = OnlineArtworkService(transport: transport, clock: clock, keys: .fake(store: credentials),
                                              isSwitchOn: { true }, isolated: isolated, minimumInterval: 0)
            return FlayerTitleDetailService(
                reader: .init(databaseURL: library.library.databaseURL, fileExists: { _ in true }),
                store: store, posters: FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: true), online: online,
                allowsMatching: { self.matching }, recordsHistory: { self.history }, isPassive: false, now: { [clock] in clock.now() })
        }

        func match(media: TMDBMediaType = .movie) throws {
            if media == .movie {
                try store.lockMatch(key: title.key, provider: "tmdb", providerID: "71")
                return
            }
            let jpeg = ArtworkTestSupport.jpeg(width: 300, height: 450)
            let artwork = try ArtworkImageNormalizer.normalize(jpeg)
            try store.store(artwork, key: title.key, source: .online, provider: "tmdb", providerID: "71",
                            contentFacts: PosterContentFacts(media: media, genreIDs: []))
        }

        func finish() { library.finish() }
    }

    private func collect<Value>(_ stream: AsyncStream<Value>) async -> [Value] {
        var updates: [Value] = []
        for await update in stream { updates.append(update) }
        return updates
    }

    @Test func offNoMatchAndIsolationNeverContactTransportOrReadCredentials() async throws {
        let r = try Rig()
        defer { r.finish() }
        let service = r.service()
        #expect(await collect(service.titleDetails(for: r.title)) == [.none(.noMatch)])
        try r.match()
        r.matching = false
        #expect(await collect(service.titleDetails(for: r.title)) == [.none(.matchingOff)])
        r.matching = true
        r.history = false
        #expect(await collect(service.titleDetails(for: r.title)) == [.none(.historyOff)])
        r.history = true
        #expect(await collect(r.service(isolated: true).titleDetails(for: r.title)) == [.none(.isolated)])
        #expect(r.credentials.reads == 0)
        #expect(await r.transport.calls.isEmpty)
    }

    @Test func diskCacheExpiresAndYieldsStaleBeforeRevalidation() async throws {
        let r = try Rig()
        defer { r.finish() }
        try r.match()
        let service = r.service()
        let first = await collect(service.titleDetails(for: r.title, language: "en"))
        guard case .ready(let details, .fresh)? = first.last else {
            Issue.record("Expected title details from the fixture")
            return
        }
        #expect(first == [.loading, .ready(details, freshness: .fresh)])
        let initialCalls = await r.transport.calls
        #expect(!initialCalls.isEmpty)
        let cached = await collect(r.service().titleDetails(for: r.title, language: "en-US"))
        #expect(cached == [.ready(details, freshness: .fresh)])
        #expect(await r.transport.calls == initialCalls)

        r.clock.advance(seconds: TitleDetailCache.lifetime)
        await r.transport.configure(overview: "A new description.", holdNext: true)
        var updates = service.titleDetails(for: r.title, language: "en").makeAsyncIterator()
        try #require(await updates.next() == .ready(details, freshness: .refreshing))
        await r.transport.waitForHeldRequest()
        await r.transport.resume()
        guard case .ready(let refreshed, .fresh)? = await updates.next() else {
            Issue.record("Expected the refreshed title")
            return
        }
        #expect(refreshed.overview == "A new description.")
        #expect(await updates.next() == nil)

        r.clock.advance(seconds: TitleDetailCache.lifetime)
        await r.transport.configure(fails: true)
        #expect(await collect(service.titleDetails(for: r.title, language: "en")) ==
                [.ready(refreshed, freshness: .refreshing), .ready(refreshed, freshness: .stale)])
    }

    @Test func storedMediaTypeDrivesLazySeasonAndIndependentLanguageCaches() async throws {
        let r = try Rig()
        defer { r.finish() }
        try r.match(media: .tv)
        let service = r.service()
        _ = await collect(service.titleDetails(for: r.title, language: "en"))
        let beforeSeason = await r.transport.calls
        #expect(beforeSeason.contains { $0.path == "/3/tv/71" && $0.language == "en-US" })
        #expect(!beforeSeason.contains { $0.path.contains("/season/") })
        let season = await collect(service.seasonDetails(for: r.title, seasonNumber: 1, language: "en"))
        guard case .ready(let details, .fresh)? = season.last else {
            Issue.record("Expected the selected season")
            return
        }
        #expect(details.seasonNumber == 1)
        #expect(await r.transport.calls.filter { $0.path.contains("/season/") }.map(\.path) == ["/3/tv/71/season/1"])
        #expect(await collect(service.seasonDetails(for: r.title, seasonNumber: 1, language: "en")) == [.ready(details, freshness: .fresh)])
        _ = await collect(service.titleDetails(for: r.title, language: "de"))
        #expect(await r.transport.calls.contains { $0.path == "/3/tv/71" && $0.language == "de-DE" })
    }

    @Test func clearingBothArtworkCachesRemovesEnrichmentAndInFlightWorkCannotRestoreIt() async throws {
        let r = try Rig()
        defer { r.finish() }
        try r.match()
        let service = r.service()
        _ = await collect(service.titleDetails(for: r.title, language: "en"))
        #expect(FileManager.default.fileExists(atPath: r.store.detailCache.directory.path))
        _ = r.store.clearOnlineArtwork()
        #expect(!FileManager.default.fileExists(atPath: r.store.detailCache.directory.path))
        let callsBeforeClear = await r.transport.calls.count
        await r.transport.configure(holdNext: true)
        var updates = service.titleDetails(for: r.title, language: "en").makeAsyncIterator()
        try #require(await updates.next() == .loading)
        await r.transport.waitForHeldRequest()
        r.store.clearCache()
        await r.transport.resume()
        #expect(await updates.next() == .unavailable)
        #expect(await updates.next() == nil)
        #expect(!FileManager.default.fileExists(atPath: r.store.detailCache.directory.path))
        #expect(await r.transport.calls.count == callsBeforeClear + 1)
    }

    @Test func normalizedAssetsAndMetadataAreCachedWithoutCredentialsOrLocalPaths() async throws {
        let r = try Rig()
        defer { r.finish() }
        try r.match()
        let service = r.service()
        let updates = await collect(service.titleDetails(for: r.title, language: "en"))
        guard case .ready(let details, .fresh)? = updates.last else {
            Issue.record("Expected title details from the fixture")
            return
        }
        let image = try #require(details.backdrop)
        #expect(await service.onlineImage(image, for: r.title, pixelWidth: 300, language: "en") != nil)
        #expect(await r.service().onlineImage(image, for: r.title, pixelWidth: 200, language: "en") != nil)
        #expect(await r.transport.calls.filter { $0.path.hasSuffix("/harbour.jpg") }.count == 1)
        let files = try FileManager.default.contentsOfDirectory(at: r.store.detailCache.directory, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
        for file in files {
            let bytes = try Data(contentsOf: file)
            let containsSecret = bytes.range(of: Data(OnlineFixtures.key.utf8)) != nil || file.lastPathComponent.contains(OnlineFixtures.key)
            let containsLocalPath = bytes.range(of: Data(r.title.resumeItem.url.path.utf8)) != nil
            #expect(!containsSecret)
            #expect(!containsLocalPath)
        }
    }
}
