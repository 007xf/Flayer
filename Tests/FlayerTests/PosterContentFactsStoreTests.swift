import Foundation
import Testing
@testable import Flayer

private func genreMovie(id: Int, title: String, date: String, poster: String, genres: [Int]?) -> [String: Any] {
    var row = OnlineFixtures.tmdbMovie(id: id, title: title, date: date, poster: poster)
    if let genres { row["genre_ids"] = genres }
    return row
}

private func genreShow(id: Int, name: String, date: String, poster: String, genres: [Int]?) -> [String: Any] {
    var row = OnlineFixtures.tmdbShow(id: id, name: name, date: date, poster: poster)
    if let genres { row["genre_ids"] = genres }
    return row
}

@MainActor
@Suite("Poster content facts: TMDB answer to store", .serialized)
struct PosterContentFactsStoreTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let transport: FakeArtworkTransport
        let client: TMDBClient
        let resolver: ArtworkResolver
    }

    private func rig(_ router: FakeArtworkTransport.Router) throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("content-facts")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport(router)
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: true, sampleFrames: false)
        let client = TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(OnlineFixtures.key), origin: .saved),
                                queue: ArtworkRequestQueue(transport: transport, clock: clock), clock: clock, userAgent: "Flayer/test")
        return Rig(root: root, library: library, store: store, transport: transport, client: client,
                   resolver: ArtworkResolver(store: store, producer: producer, clock: { clock.now() }))
    }

    private func finish(_ r: Rig) {
        r.store.close(); r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    @Test func aMovieMatchKeepsItsGenreIDsAndTheMovieFlag() async throws {
        var router = FakeArtworkTransport.Router()
        router.tmdbMovies = [genreMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg", genres: [18, 53, 35])]
        let r = try rig(router)
        defer { finish(r) }
        let match = try #require(try await r.client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)))
        #expect(match.contentFacts == PosterContentFacts(media: .movie, genreIDs: [18, 53, 35]))
    }

    @Test func aSeriesMatchKeepsTheTVFlagAndAnAnswerWithoutGenresKeepsAnEmptyList() async throws {
        var router = FakeArtworkTransport.Router()
        router.tmdbShows = [genreShow(id: 9, name: "Harbour Lights", date: "2018-01-10", poster: "/hl.jpg", genres: nil)]
        let r = try rig(router)
        defer { finish(r) }
        let match = try #require(try await r.client.match(for: ArtworkQuery(title: "Harbour Lights", year: 2018, kind: .series)))
        #expect(match.contentFacts == PosterContentFacts(media: .tv, genreIDs: []))
    }

    @Test func candidatesCarryTheFactsOfTheirOwnRow() async throws {
        var router = FakeArtworkTransport.Router()
        router.tmdbMovies = [genreMovie(id: 1, title: "Quiet Salt", date: "2020-06-05", poster: "/a.jpg", genres: [16]),
                             genreMovie(id: 2, title: "Quiet Salt", date: "2020-06-05", poster: "/b.jpg", genres: [99, 10402])]
        let r = try rig(router)
        defer { finish(r) }
        let list = try await r.client.candidates(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))
        #expect(list.map(\.contentFacts) == [PosterContentFacts(media: .movie, genreIDs: [16]), PosterContentFacts(media: .movie, genreIDs: [99, 10402])])
    }

    @Test func theRequestsAreExactlyTheOnesThatWentOutBeforeAndCarryNoGenreField() async throws {
        var router = FakeArtworkTransport.Router()
        router.tmdbMovies = [genreMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg", genres: [18])]
        let r = try rig(router)
        defer { finish(r) }
        _ = try await r.client.poster(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))
        let paths = r.transport.requests.map { $0.url.path }
        #expect(paths == ["/3/search/movie", "/3/configuration", "/t/p/w500/qs.jpg"])
        let search = try #require(r.transport.requests.first)
        let names = (URLComponents(url: search.url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map(\.name).sorted()
        #expect(names == ["api_key", "include_adult", "language", "query"])
        #expect(search.method == "GET" && search.body == nil)
    }

    @Test func theResolverStoresTheFactsWithThePosterRecordAndTheyAreReadBackFromTheMediaItem() async throws {
        var router = FakeArtworkTransport.Router()
        router.tmdbMovies = [genreMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg", genres: [16, 10751])]
        let r = try rig(router)
        defer { finish(r) }
        let outcome = await r.resolver.resolve(ArtworkItem(url: URL(fileURLWithPath: "/Volumes/Films/Quiet Salt (2020).mkv")))
        let record = try #require(outcome.record)
        #expect(record.provider == "tmdb" && record.providerID == "501")
        #expect(record.contentFacts == PosterContentFacts(media: .movie, genreIDs: [16, 10751]))
        #expect(r.store.contentFacts(forKey: outcome.key) == PosterContentFacts(media: .movie, genreIDs: [16, 10751]))
        #expect(AudioContentKindTable.kind(of: try #require(record.contentFacts)) == .animation)
        // A reopened store (a second connection) reads the same.
        let again = try ArtworkStore(databaseURL: r.library.databaseURL, directories: r.library.artworkDirectories)
        defer { again.close() }
        #expect(again.contentFacts(forKey: outcome.key)?.genreIDs == [16, 10751])
    }

    @Test func aPosterFromAnotherSourceHasNoFacts() async throws {
        let r = try rig(FakeArtworkTransport.Router())
        defer { finish(r) }
        let outcome = await r.resolver.resolve(ArtworkItem(url: URL(fileURLWithPath: "/Volumes/Films/Nothing Known Here (1999).mkv")))
        #expect(outcome.record?.contentFacts == nil)
        #expect(r.store.contentFacts(forKey: outcome.key) == nil)
    }

    @Test func aLibraryFromBeforeTheColumnsLoadsUnchangedAndStartsKeepingFacts() throws {
        let root = try ArtworkTestSupport.scratchFolder("content-legacy")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: url)
        let directories = library.artworkDirectories
        library.close()
        // Rebuild the artwork table in its old shape (no content columns) and put a row in it.
        let raw = try SQLiteDatabase(path: url.path)
        try raw.execute("DROP TABLE artwork;")
        try raw.execute(ArtworkSchema.statements)
        #expect(!raw.columnExists("content_media", in: "artwork"))
        try raw.run("INSERT INTO artwork (title_key, source, provider, provider_id, file, fetched_at) VALUES ('old', 'online', 'tmdb', '7', '', 1)")
        raw.close()

        let store = try ArtworkStore(databaseURL: url, directories: directories)
        defer { store.close() }
        let old = try #require(store.record(forKey: "old"))
        #expect(old.provider == "tmdb" && old.providerID == "7" && old.contentFacts == nil)
        let check = try SQLiteDatabase(path: url.path)
        defer { check.close() }
        #expect(check.columnExists("content_media", in: "artwork") && check.columnExists("content_genres", in: "artwork"))
        #expect(check.userVersion == 3, "no version change")

        let picture = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 2))
        let stored = try store.store(picture, key: "new", source: .online, provider: "tmdb", providerID: "8",
                                     contentFacts: PosterContentFacts(media: .tv, genreIDs: [99]))
        #expect(store.record(forKey: "new")?.contentFacts == PosterContentFacts(media: .tv, genreIDs: [99]) && stored.contentFacts?.genreIDs == [99])
        // A refresh of the same title without new facts keeps them; another title does not inherit them.
        _ = try store.store(picture, key: "new", source: .online, provider: "tmdb", providerID: "8")
        #expect(store.contentFacts(forKey: "new")?.genreIDs == [99])
        _ = try store.store(picture, key: "new", source: .online, provider: "tmdb", providerID: "9")
        #expect(store.contentFacts(forKey: "new") == nil)
    }
}
