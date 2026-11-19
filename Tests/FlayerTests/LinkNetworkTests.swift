import Foundation
import Testing
@testable import Flayer

/// Resolve-only checks against the real platforms. Never part of a normal run: FLAYER_LINK_NETWORK_TEST=1 turns it on.
/// Nothing plays, nobody signs in, and the only cookies are the visitor cookies that Flayer's own non-persistent
/// browser store receives from the platform's front page (no system browser is read). The addresses are public
/// videos that the helper's own test suite names; a removed video or a platform that changed shows as a known issue.
@Suite("Link resolution against the real platforms (gated)", .serialized)
@MainActor
struct LinkNetworkTests {
    private static let enabled = ProcessInfo.processInfo.environment["FLAYER_LINK_NETWORK_TEST"] == "1"

    private func resolver() -> NativeLiveResolver {
        let session = LiveHTTPSession(store: LiveSessionStore())
        let defaults = UserDefaults(suiteName: "flayer.link-network-test." + UUID().uuidString)!
        let browser = LiveBrowserSessionStore(httpSession: session, persistent: false, preferences: defaults)
        return NativeLiveResolver(session: session, cookieProvider: browser)
    }

    private func resolve(_ text: String) async throws -> LiveRoomResolution {
        let address = try #require(LinkExtractor.extract(from: text).url)
        return try await resolver().resolve(url: address, probe: false, nonLivePolicy: .best)
    }

    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aLongEstablishedBilibiliVideoPageResolvesFromAShareSentence() async throws {
        let share = "【示例】 https://www.bilibili.com/video/BV13x41117TL/?share_source=copy_web&vd_source=0123456789abcdef"
        let resolution = try await resolve(share)
        #expect(resolution.room.isLive != true)
        #expect(!resolution.candidates.isEmpty)
        print("bilibili: best \(resolution.selected.height ?? 0)p, \(resolution.candidates.count) renditions, warnings: \(resolution.warnings)")
    }

    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aPublicYouTubeVideoResolves() async throws {
        let resolution = try await resolve("Watch on YouTube https://youtu.be/jNQXAC9IVRw?si=AbCdEf")
        #expect(resolution.room.isLive != true && !resolution.candidates.isEmpty)
        print("youtube: best \(resolution.selected.height ?? 0)p, \(resolution.candidates.count) renditions")
    }

    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aDouyinVideoPageResolvesOrSaysWhy() async throws {
        // The helper's own test video; Douyin removes videos and changes its pages, so a failure is a known issue,
        // but its message must be about the video, never about live streams.
        do {
            let resolution = try await resolve("1.00 复制打开抖音 https://www.douyin.com/video/6961737553342991651 aBc:/ 05/12")
            #expect(!resolution.candidates.isEmpty)
        } catch let error as NativeLiveError {
            #expect(!error.message.contains("直播"), "\(error.message)")
            withKnownIssue("The Douyin video may be gone or the page changed: \(error.message)") { throw error }
        }
    }

    @Test(.enabled(if: enabled), .timeLimit(.minutes(1)))
    func theBilibiliRedirectorLeadsToTheVideoPageWithoutCookies() async throws {
        // b23.tv accepts a BV id as its path and redirects to the video's page.
        do {
            let page = try await ShortLinkResolver().resolve(URL(string: "https://b23.tv/BV13x41117TL")!)
            #expect(LinkClassifier.classify(page) == .videoPage("bilibili") && page.absoluteString.contains("BV13x41117TL"), "\(page)")
        } catch {
            withKnownIssue("The redirector did not answer as expected: \(error.localizedDescription)") { throw error }
        }
    }
}
