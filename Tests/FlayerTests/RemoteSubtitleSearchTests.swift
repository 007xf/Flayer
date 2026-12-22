import Foundation
import Testing
@testable import Flayer

/// Echo only this synthetic request's URL in its fixture release field. A wrong URL never reaches a network.
private final class EchoSubtitleProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let u = request.url, u.host == "subtitles.invalid", u.path == "/api/v1/subtitles",
              let response = HTTPURLResponse(url: u, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let row: [String: Any] = ["attributes": ["language": "en", "release": u.absoluteString,
                                      "files": [["file_id": 1, "file_name": "时轨之门.srt"]]]] // l10n-ignore
        do {
            let data = try JSONSerialization.data(withJSONObject: ["data": [row]])
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
private struct StubSubtitleCredentials: TranslationCredentialStoring {
    func token(for account: String) throws -> String? { "test-only" }
    func setToken(_ token: String?, for account: String) throws {}
}
@Suite struct RemoteSubtitleSearchTests {
    private func search(_ url: URL, metadata: OpenSubtitleSearchMetadata? = nil) async throws -> [String: String] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EchoSubtitleProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let rest = try OpenSubtitlesRESTClient(configuration: .init(endpoint: URL(string: "https://subtitles.invalid/api/v1")!),
                                               credentials: StubSubtitleCredentials(), session: session)
        let hits = try await rest.search(mediaURL: url, languages: ["en"], metadata: metadata)
        let raw = try #require(hits.first?.release)
        let items = try #require(URLComponents(string: raw)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func remoteRequestContainsOnlyCleanTitleMetadataAndLanguages() async throws {
        var url = URLComponents()
        url.scheme = "https"; url.host = "drive.invalid"; url.path = "/private-folder/星环战记 (2024) S02E03.mkv" // l10n-ignore
        url.queryItems = [.init(name: "ticket", value: "private-value")]
        let input = try #require(url.url)
        let fields = try await search(input)
        #expect(fields == ["query":"星环战记", "year":"2024", "season_number":"2", "episode_number":"3", "languages":"en"]) // l10n-ignore
    }

    @Test func vodUsesStoredTitleAndYearAndIdentityEpisodeInsteadOfDisplayName() async throws {
        let store = VodItemStore(databaseURL: nil)
        let id = VodStableIdentity(titleKey: "a19c03b4d27f1e25", episodeNumber: 7, displayName: "雾港的回声.mkv") // l10n-ignore
        let url = try #require(VodURLCodec.encode(id))
        let record = VodItemRecord(path: url.absoluteString, titleKey: id.titleKey, title: "星环战记", year: 2023, // l10n-ignore
                                   sourceID: UUID(), vodID: "1", line: "1", episode: 7)
        try store.save(record, persistHistory: false)
        let card = VodTitle(id: "card", titleKey: id.titleKey, title: "晴空物语", year: 2024, season: 2, offers: []) // l10n-ignore
        let metadata = try #require(store.subtitleQuery(for: url, playingTitle: card))
        let fields = try await search(url, metadata: metadata)
        #expect(fields == ["query":"星环战记", "year":"2023", "season_number":"2", "episode_number":"7", "languages":"en"]) // l10n-ignore
    }

    @Test func sourceAddressIsNeverTheQueryAndMissingFileStillSearchesByName() async throws {
        let source = URL(string: "https://example.org/account/")!.appendingPathComponent("晴空物语.mkv") // l10n-ignore
        let safe = try #require(OpenSubtitleSearchMetadata.forSource(source.absoluteString, url: source))
        #expect(safe.title == "晴空物语") // l10n-ignore
        let hostOnly = URL(string: "https://example.org/")!
        #expect(OpenSubtitleSearchMetadata.forSource(hostOnly.absoluteString, url: hostOnly) == nil)
        let folder = try ArtworkTestSupport.scratchFolder("subs-missing"); defer { try? FileManager.default.removeItem(at: folder) }
        let fields = try await search(folder.appendingPathComponent("晴空物语.mkv")) // l10n-ignore
        #expect(fields == ["query": "晴空物语", "languages": "en"]) // l10n-ignore
    }

    @Test func smallAndLargeLocalFileDoNotNeedDifferentSearchActions() async throws {
        let root = try ArtworkTestSupport.scratchFolder("subs")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("时轨之门.mkv") // l10n-ignore
        try Data(repeating: 0, count: 131_072).write(to: url)
        let large = try await search(url)
        #expect(large["moviehash"] == "0000000000020000" && large["query"] == "时轨之门") // l10n-ignore
        try Data([0]).write(to: url)
        let small = try await search(url)
        #expect(small == ["query": "时轨之门", "languages": "en"]) // l10n-ignore
    }

    @MainActor @Test func sameLeafRemoteItemsHaveDifferentCacheFilesAndStaleResultsAreDropped() async throws {
        let a = URL(string: "https://example.org/one/")!.appendingPathComponent("时轨之门.mkv") // l10n-ignore
        let b = URL(string: "https://example.org/two/")!.appendingPathComponent("时轨之门.mkv") // l10n-ignore
        let hit = OnlineSubtitleHit(id: "1", language: "en", fileName: "时轨之门.srt", release: "", rating: 0, downloads: 0, format: "srt", downloadID: "1") // l10n-ignore
        let t = OnlineSubtitleState.Target(url: a, generation: 1, cacheGeneration: nil)
        let other = OnlineSubtitleState.Target(url: b, generation: 2, cacheGeneration: nil)
        #expect(OnlineSubtitleState.cacheFileName(t, hit: hit) != OnlineSubtitleState.cacheFileName(other, hit: hit))
        let state = OnlineSubtitleState(snapshot: .init())
        var current = t
        let task = state.search(for: t, current: { current }, using: { _, _ in current = other; return [hit] })
        await task.value
        #expect(state.hits.isEmpty && state.message == nil)
    }
}
