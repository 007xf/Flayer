import Foundation
import Testing
@testable import Flayer

private struct RequestSubtitleCredentials: TranslationCredentialStoring {
    func token(for account: String) throws -> String? { "fixture" }
    func setToken(_ token: String?, for account: String) throws {}
}

extension DriveStubSerial {
    @Suite(.serialized) struct RemoteSubtitleRequestTests {
        private func client() throws -> OpenSubtitlesRESTClient {
            DriveStubProtocol.install(answers: [.init(body: Data(#"{"data":[]}"#.utf8))])
            return try .init(configuration: .init(endpoint: URL(string: "https://subtitles.invalid/api/v1")!),
                             credentials: RequestSubtitleCredentials(), session: URLSession(configuration: DriveStubProtocol.configuration))
        }
        private func fields(_ request: URLRequest) -> [String:String] {
            let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
            return Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        }
        @Test func storedPunctuationIsSpacedInTheActualRequest() async throws {
            let store = VodItemStore(databaseURL: nil)
            let id = VodStableIdentity(titleKey: "a19c03b4d27f1e25", episodeNumber: 2, displayName: "晴空物语") // l10n-ignore
            let url = try #require(VodURLCodec.encode(id))
            try store.save(.init(path: url.absoluteString, titleKey: id.titleKey, title: "时轨之门/前传?", year: 2024, // l10n-ignore
                                 sourceID: UUID(), vodID: "1", line: "1", episode: 2), persistHistory: false)
            let metadata = try #require(store.subtitleQuery(for: url, playingTitle: nil))
            _ = try await client().search(mediaURL: url, languages: [], metadata: metadata)
            let request = try #require(DriveStubProtocol.requests.first)
            #expect(fields(request)["query"] == "时轨之门 前传") // l10n-ignore
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "Flayer v\(AppInfo.version)")
        }
        @Test func noFilenameMeansNoRequestEvenIfTheSourceRepeatsItsAddressOrLeaf() async throws {
            for hostPath in ["https://example.com/v/9f8e7d6c5b4a3210", "https://example.com/v/asset-reference"] {
                let url = try #require(URL(string: hostPath))
                for title in [nil, url.absoluteString, url.lastPathComponent] as [String?] {
                    let service = try client()
                    let metadata = OpenSubtitleSearchMetadata.forSource(title, url: url)
                    #expect(metadata == nil)
                    do {
                        _ = try await service.search(mediaURL: url, languages: [], metadata: metadata)
                        Issue.record("Missing search metadata should stop the request")
                    } catch { #expect(error is SubtitleOnlineError) }
                    #expect(DriveStubProtocol.requests.isEmpty)
                }
            }
            #expect(DriveStubProtocol.requests.isEmpty)
        }
        @Test func filenameIsDecodedOnceAndOnlyTitleAndNumbersLeaveTheDevice() async throws {
            var parts = URLComponents(string: "https://example.com")!
            parts.path = "/media/晴空物语.S01E02.mkv" // l10n-ignore
            parts.query = "token=abc"
            let url = try #require(parts.url)
            _ = try await client().search(mediaURL: url)
            let request = try #require(DriveStubProtocol.requests.first)
            #expect(fields(request) == ["query":"晴空物语", "season_number":"1", "episode_number":"2"]) // l10n-ignore
            let all = [request.url?.absoluteString ?? "", String(describing: request.allHTTPHeaderFields), String(decoding: request.httpBody ?? Data(), as: UTF8.self)].joined()
            #expect(!all.contains("token") && !all.contains("abc") && !all.contains("example.com"))
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "Flayer v\(AppInfo.version)")
        }
    }
}
