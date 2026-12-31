import Foundation
import Testing
@testable import Flayer

private struct PathFixtureCredentials: TranslationCredentialStoring {
    func token(for account: String) throws -> String? { "fixture" }
    func setToken(_ token: String?, for account: String) throws {}
}

extension DriveStubSerial {
    @Suite(.serialized) struct RemoteSubtitlePathPrivacy073Tests {
        @Test func requestNeverIncludesFoldersFromRemoteDisplayPaths() async throws {
            let endpoint = try #require(URL(string: "https://subtitles.invalid/api/v1"))
            let asset = try #require(URL(string: "https://source.invalid/v/opaque"))
            let session = URLSession(configuration: DriveStubProtocol.configuration)
            defer { session.invalidateAndCancel() }
            let client = try OpenSubtitlesRESTClient(configuration: .init(endpoint: endpoint), credentials: PathFixtureCredentials(), session: session)
            let film = "晴空物语" // l10n-ignore
            let file = film + ".S01E02.mkv"
            let cases: [(name: String, episodic: Bool)] = [
                ("/Volumes/PrivateFolder/" + film, false), ("~/PrivateFolder/" + film, false),
                (#"\\fixture.invalid\PrivateFolder\"# + film, false), (#"C:\PrivateFolder\"# + film, false),
                ("d:/PrivateFolder/" + film, false), ("PrivateFolder/nested/" + file, true),
                (#"PrivateFolder\nested\"# + file, true)
            ]
            for sample in cases {
                DriveStubProtocol.install(answers: [.init(body: Data(#"{"data":[]}"#.utf8))])
                let metadata = try #require(OpenSubtitleSearchMetadata.forSource(sample.name, url: asset))
                _ = try await client.search(mediaURL: asset, languages: [], metadata: metadata)
                let request = try #require(DriveStubProtocol.requests.first)
                let url = try #require(request.url)
                let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                let expected = sample.episodic ? ["query": film, "season_number": "1", "episode_number": "2"] : ["query": film]
                #expect(Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") }) == expected)
                #expect(DriveStubProtocol.requests.count == 1 && request.httpBody == nil)
            }
        }
    }
}
