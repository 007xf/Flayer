import Foundation
import Testing
@testable import Flayer

@Suite("Native live login hydration")
struct NativeLiveCookieHydrationTests {
    @Test func firstNativeAdapterReadSeesTheRestoredStore() async throws {
        let cookie = try #require(HTTPCookie(properties: [
            .domain: ".bilibili.com", .path: "/", .name: "SESSDATA", .value: "fixture-only"
        ]))
        let provider = StoredLoginFixture(cookie: cookie)
        let session = LiveHTTPSession(store: .init(), session: URLSession(configuration: .ephemeral))
        let adapter = NativeLoginFixture()
        let resolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: session,
                                          cookieProvider: provider, capabilities: .init())
        let page = URL(string: "https://live.bilibili.com/1234")!
        let options = LiveRankingOptions(decoders: .init(hardware: []))

        #expect(await session.store.cookiesForPlatform(adapter.platform.id).isEmpty)
        let first = try await resolver.resolve(url: page, probe: false, options: options)
        #expect(first.room.title == "Restored login")
        let next = try await resolver.resolve(url: page, probe: false, options: options)
        #expect(next.room.title == "Restored login")
        #expect(await provider.storedPlatforms == ["bilibili"])
    }
}

private actor StoredLoginFixture: LiveCookieProviding {
    let cookie: HTTPCookie
    private(set) var storedPlatforms: [String] = []

    init(cookie: HTTPCookie) { self.cookie = cookie }

    func storedCookies(platformID: String) async -> [HTTPCookie] {
        storedPlatforms.append(platformID)
        return [cookie]
    }

    func anonymousCookies(platformID: String) async -> [HTTPCookie] { [] }
}

private struct NativeLoginFixture: LiveSiteAdapter {
    let platform = LivePlatformMatcher.info("bilibili")

    func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }

    func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        let hasLogin = await session.store.header(for: match.normalizedURL, platformID: platform.id) != nil
        return .init(platform: platform, roomID: match.roomID ?? "", pageURL: match.normalizedURL,
                     title: hasLogin ? "Restored login" : "Anonymous", status: .live)
    }

    func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        [.init(id: "fixture", variantID: "original", label: "Original",
               url: URL(string: "https://media.example.invalid/stream.m3u8")!, transport: .hls, lineID: "default")]
    }
}
