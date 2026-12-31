import Foundation
import Testing
@testable import Flayer

extension DriveStubSerial {
    @Suite(.serialized) @MainActor struct OpenSubtitlesAppKey073R3ClassicTests {
        @Test func classicSearchPublishesExpiryOnceWithResultsEmptyAndFailure() async throws {
            let media = URL(fileURLWithPath: "/fixture/时轨之门.mkv") // l10n-ignore
            let prompt = "Choose a subtitle to download from OpenSubtitles."
            let searching = "Searching OpenSubtitles…"
            let expiry = OpenSubtitlesRESTError.signInExpired.localizedDescription
            for outcome in ["results", "empty", "failure", "no-expiry", "failed-download"] {
                let expires = outcome != "no-expiry"
                let vault = Osub073Vault(token: expires ? Osub073.token : nil)
                let keys = try Osub073.keys(["format": 1, "opensubtitles": Osub073.built])
                var answers: [DriveStubProtocol.Answer] = expires ? [.init(status: 401)] : []
                answers.append(outcome == "failure" ? .init(status: 429) : .init(body: outcome == "empty" ? Osub073.empty : Osub073.rows))
                if outcome == "failed-download" { answers.append(.init(status: 429)) }
                DriveStubProtocol.install(answers: answers)

                let jobs = ClassicSubtitleJobs(subtitles: SubtitleController(), mediaGeneration: { 1 }, cacheGeneration: { nil })
                var osd: [String] = [], choices: [[String]] = [], chooserText: [String] = []
                await SubtitleOnlineService.$openSubtitlesClient.withValue({ config in
                    try OpenSubtitlesRESTClient(configuration: config, credentials: vault,
                        session: .init(configuration: DriveStubProtocol.configuration), keys: keys)
                }) {
                    let job = AppState.searchSubtitlesOnline(mediaURL: media, userAgent: "Fixture", languages: [], jobs: jobs,
                        while: { true }, choose: { hits, text in
                            choices.append(hits.map(\.id)); chooserText.append(text)
                            return outcome == "failed-download" ? hits.first : nil
                        }, install: { _, _ in Issue.record("no install expected") }, osd: { text, _ in osd.append(text) })
                    await job.value
                }
                switch outcome {
                case "results":
                    #expect(choices == [["42"]] && chooserText == [expiry + "\n\n" + prompt])
                    #expect(osd == [searching])
                case "empty":
                    #expect(choices.isEmpty && chooserText.isEmpty)
                    #expect(osd == [searching, expiry + " No subtitles found for this file"])
                case "failure":
                    #expect(choices.isEmpty && chooserText.isEmpty)
                    #expect(osd == [searching, expiry + " Subtitle search failed: " + OpenSubtitlesRESTError.rateLimited.localizedDescription])
                case "failed-download": // the chooser has shown the expiry; the failure does not repeat it
                    #expect(chooserText == [expiry + "\n\n" + prompt] && osd == [searching, "Downloading EN subtitle…",
                        "Subtitle search failed: " + OpenSubtitlesRESTError.rateLimited.localizedDescription])
                default:
                    #expect(choices == [["42"]] && chooserText == [prompt] && osd == [searching])
                }
                let requests = DriveStubProtocol.requests
                #expect(requests.map(\.httpMethod) == (outcome == "failed-download" ? ["GET", "GET", "POST"] : expires ? ["GET", "GET"] : ["GET"]))
                #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "Fixture" })
            }
        }
    }
}
